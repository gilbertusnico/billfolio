-- 0033: Delete drafts, void issued invoices (decisions 2026-12-08)
--
--   * DRAFT invoices can be deleted. Nothing else can (paid ones were already
--     locked by 0032). Deleting a draft leaves a gap in the numbering; accepted.
--   * Issued, unpaid invoices (PENDING, including overdue, or FAILED) can be
--     voided instead: status VOID, voided_at stamped, number kept. A VOID invoice
--     is final, like a PAID one.
--   * Not voidable or deletable: an invoice the client has reported paying (verify
--     it first) and the down-payment invoice of a proposal.
--   * invoices.proposal_id links a DP invoice back to its proposal, so the app can
--     tell which invoices are DP invoices (proposals are only visible to their agency).
--
-- report_invoice_payment, verify_reported_payment and create-snap-token already act
-- on PENDING invoices only, so a VOID invoice cannot be reported, verified or paid.

BEGIN;

-- ---------------------------------------------------------------------------
-- 1. VOID status and columns
-- ---------------------------------------------------------------------------
ALTER TABLE public.invoices DROP CONSTRAINT IF EXISTS invoices_status_check;
ALTER TABLE public.invoices
  ADD CONSTRAINT invoices_status_check
  CHECK (status IN ('DRAFT', 'PENDING', 'PAID', 'FAILED', 'VOID'));

ALTER TABLE public.invoices
  ADD COLUMN IF NOT EXISTS voided_at timestamptz,
  ADD COLUMN IF NOT EXISTS proposal_id uuid REFERENCES public.proposals(id) ON DELETE SET NULL;

-- ---------------------------------------------------------------------------
-- 2. Link DP invoices to their proposal, now and from here on
-- ---------------------------------------------------------------------------
UPDATE public.invoices AS i
SET proposal_id = p.id
FROM public.proposals AS p
WHERE p.dp_invoice_id = i.id
  AND i.proposal_id IS DISTINCT FROM p.id;

CREATE OR REPLACE FUNCTION public.link_proposal_dp_invoice()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.dp_invoice_id IS NOT NULL THEN
    UPDATE public.invoices
    SET proposal_id = NEW.id
    WHERE id = NEW.dp_invoice_id
      AND proposal_id IS DISTINCT FROM NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.link_proposal_dp_invoice() FROM PUBLIC;

DROP TRIGGER IF EXISTS proposals_link_dp_invoice ON public.proposals;
CREATE TRIGGER proposals_link_dp_invoice
  AFTER INSERT OR UPDATE OF dp_invoice_id ON public.proposals
  FOR EACH ROW
  EXECUTE FUNCTION public.link_proposal_dp_invoice();

-- ---------------------------------------------------------------------------
-- 3. Invoice guard (replaces the 0032 body; same trigger, invoices_lock_paid)
--    pg_trigger_depth() > 1: change made by an FK cascade or one of our own
--    triggers (deleting a client/bank/company, linking a DP invoice): allowed.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.lock_paid_invoice()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_is_dp boolean;
BEGIN
  IF pg_trigger_depth() > 1 THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  v_is_dp := OLD.proposal_id IS NOT NULL
    OR EXISTS (SELECT 1 FROM public.proposals WHERE dp_invoice_id = OLD.id);

  IF TG_OP = 'DELETE' THEN
    IF OLD.status = 'PAID' THEN
      RAISE EXCEPTION 'A paid invoice cannot be deleted.'
        USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.status <> 'DRAFT' THEN
      RAISE EXCEPTION 'Only draft invoices can be deleted. Void an issued invoice instead.'
        USING ERRCODE = 'check_violation';
    END IF;
    IF v_is_dp THEN
      RAISE EXCEPTION 'This is the down-payment invoice of a proposal and cannot be deleted.'
        USING ERRCODE = 'check_violation';
    END IF;
    RETURN OLD;
  END IF;

  -- PAID and VOID are final: only notes and the share-link marker may change.
  IF OLD.status IN ('PAID', 'VOID') THEN
    IF ROW(
         NEW.status, NEW.paid_at, NEW.voided_at, NEW.number, NEW.company_id, NEW.client_id,
         NEW.client_snapshot, NEW.project_name, NEW.invoice_date, NEW.due_date,
         NEW.items, NEW.tax_rate, NEW.discount, NEW.subtotal, NEW.tax_amount,
         NEW.grand_total, NEW.bank_account_id, NEW.bank_snapshot
       ) IS DISTINCT FROM ROW(
         OLD.status, OLD.paid_at, OLD.voided_at, OLD.number, OLD.company_id, OLD.client_id,
         OLD.client_snapshot, OLD.project_name, OLD.invoice_date, OLD.due_date,
         OLD.items, OLD.tax_rate, OLD.discount, OLD.subtotal, OLD.tax_amount,
         OLD.grand_total, OLD.bank_account_id, OLD.bank_snapshot
       )
    THEN
      IF OLD.status = 'PAID' THEN
        RAISE EXCEPTION 'This invoice is paid and can no longer be changed.'
          USING ERRCODE = 'check_violation';
      END IF;
      RAISE EXCEPTION 'This invoice was voided and can no longer be changed.'
        USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.status = 'VOID' THEN
    IF OLD.status NOT IN ('PENDING', 'FAILED') THEN
      RAISE EXCEPTION 'Only issued, unpaid invoices can be voided. Delete a draft instead.'
        USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.payment_reported_at IS NOT NULL THEN
      RAISE EXCEPTION 'The client has reported a payment for this invoice. Verify it before voiding.'
        USING ERRCODE = 'check_violation';
    END IF;
    IF v_is_dp THEN
      RAISE EXCEPTION 'This is the down-payment invoice of an approved proposal and cannot be voided.'
        USING ERRCODE = 'check_violation';
    END IF;
    NEW.voided_at := now();
  ELSIF NEW.voided_at IS DISTINCT FROM OLD.voided_at THEN
    RAISE EXCEPTION 'voided_at is set only by voiding an invoice.'
      USING ERRCODE = 'check_violation';
  END IF;

  RETURN NEW;
END;
$$;

-- ---------------------------------------------------------------------------
-- 4. void_invoice: the one way the app voids an invoice
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.void_invoice(p_invoice_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_company_id uuid;
BEGIN
  SELECT company_id INTO v_company_id
  FROM public.invoices
  WHERE id = p_invoice_id;

  IF v_company_id IS NULL THEN
    RETURN false;
  END IF;

  IF NOT (public.is_super_admin() OR public.is_company_member(v_company_id)) THEN
    RAISE EXCEPTION 'Not authorized'
      USING ERRCODE = '42501';
  END IF;

  UPDATE public.invoices
  SET status = 'VOID',
      updated_at = now()
  WHERE id = p_invoice_id;

  RETURN found;
END;
$$;

REVOKE ALL ON FUNCTION public.void_invoice(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_invoice(uuid) TO authenticated;

-- ---------------------------------------------------------------------------
-- 5. get_public_invoice also returns voided_at (identical to 0032 otherwise)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_public_invoice(p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_out jsonb;
BEGIN
  SELECT jsonb_build_object(
    'invoice', jsonb_build_object(
      'id', i.id,
      'number', i.number,
      'client_id', i.client_id,
      'client_snapshot', i.client_snapshot,
      'project_name', coalesce(i.project_name, ''),
      'invoice_date', i.invoice_date,
      'due_date', i.due_date,
      'tax_rate', i.tax_rate,
      'discount', i.discount,
      'subtotal', i.subtotal,
      'tax_amount', i.tax_amount,
      'grand_total', i.grand_total,
      'paid_at', i.paid_at,
      'payment_reported_at', i.payment_reported_at,
      'voided_at', i.voided_at,
      'bank_account_id', i.bank_account_id,
      'bank_snapshot', i.bank_snapshot,
      'notes', coalesce(i.notes, ''),
      'status', i.status,
      'items', i.items,
      'created_at', i.created_at,
      'updated_at', i.updated_at
    ),
    'company', jsonb_build_object(
      'id', c.id,
      'name', c.name,
      'email', coalesce(c.email, ''),
      'address', coalesce(c.address, ''),
      'logo_url', coalesce(c.logo_url, ''),
      'currency', coalesce(c.currency, 'USD'),
      'styling', coalesce(c.styling, '{}'::jsonb)
    )
  )
  INTO v_out
  FROM public.invoices AS i
  JOIN public.companies AS c ON c.id = i.company_id
  WHERE i.id = p_invoice_id
    AND c.deleted_at IS NULL;

  RETURN v_out;
END;
$$;

COMMIT;

-- ---------------------------------------------------------------------------
-- Rollback (manual; only safe while no invoice is VOID):
--   DROP FUNCTION IF EXISTS public.void_invoice(uuid);
--   DROP TRIGGER IF EXISTS proposals_link_dp_invoice ON public.proposals;
--   DROP FUNCTION IF EXISTS public.link_proposal_dp_invoice();
--   re-run lock_paid_invoice and get_public_invoice from 0032;
--   ALTER TABLE public.invoices DROP COLUMN IF EXISTS proposal_id, DROP COLUMN IF EXISTS voided_at;
--   ALTER TABLE public.invoices DROP CONSTRAINT invoices_status_check,
--     ADD CONSTRAINT invoices_status_check CHECK (status IN ('DRAFT','PENDING','PAID','FAILED'));
-- ---------------------------------------------------------------------------
