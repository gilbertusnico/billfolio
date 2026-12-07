-- 0032: Proposal link expiry, proposal PAID from its DP invoice, and paid-invoice lock
--
-- Decisions (2026-12-07):
--   * Each proposal has a link validity in days (default 30, 1-365), counted from
--     the moment it is marked SENT. Only SENT proposals expire.
--   * An expired link still opens, but shows only the title, "Proposal has been
--     expired" and the agency's WhatsApp contact. Approving is blocked server-side.
--   * Expiry is checked in real time; a pg_cron job also writes status EXPIRED hourly.
--   * Editing an expired proposal and saving it revives it: status SENT, clock restarts.
--   * A proposal becomes PAID when its DP invoice becomes PAID (one way).
--   * A PAID invoice is final: its status, amounts, items, client and bank can no
--     longer change, and it cannot be deleted. Notes and the share-link marker can.
--     FK cascades (deleting a client, bank account or company) are still allowed.
--   * The public invoice payload includes payment_reported_at.

BEGIN;

-- ---------------------------------------------------------------------------
-- 1. Expiry columns
-- ---------------------------------------------------------------------------
ALTER TABLE public.proposals
  ADD COLUMN IF NOT EXISTS validity_days integer NOT NULL DEFAULT 30,
  ADD COLUMN IF NOT EXISTS sent_at timestamptz,
  ADD COLUMN IF NOT EXISTS expires_at timestamptz;

ALTER TABLE public.proposals DROP CONSTRAINT IF EXISTS proposals_validity_days_range;
ALTER TABLE public.proposals
  ADD CONSTRAINT proposals_validity_days_range CHECK (validity_days BETWEEN 1 AND 365);

-- sent_at is stamped whenever a proposal enters SENT; expires_at always follows
-- sent_at + validity_days, so changing the validity of a live link moves its deadline.
CREATE OR REPLACE FUNCTION public.track_proposal_expiry()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.status = 'SENT'
    AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'SENT')
  THEN
    NEW.sent_at := now();
  END IF;

  NEW.expires_at := CASE
    WHEN NEW.sent_at IS NULL THEN NULL
    ELSE NEW.sent_at + make_interval(days => NEW.validity_days)
  END;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS proposals_track_expiry ON public.proposals;
CREATE TRIGGER proposals_track_expiry
  BEFORE INSERT OR UPDATE ON public.proposals
  FOR EACH ROW
  EXECUTE FUNCTION public.track_proposal_expiry();

-- Proposals already SENT before this migration get a full window from now.
UPDATE public.proposals
SET sent_at = now()
WHERE status = 'SENT'
  AND sent_at IS NULL;

-- ---------------------------------------------------------------------------
-- 2. Public proposal payload
--    SENT / APPROVED / PAID / EXPIRED resolve. An expired link (status EXPIRED,
--    or SENT past its deadline) returns only what the expired page shows.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_public_proposal(p_token uuid)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT CASE
    WHEN p.status = 'EXPIRED' OR (p.status = 'SENT' AND p.expires_at <= now()) THEN
      jsonb_build_object(
        'proposal', jsonb_build_object(
          'token', p.token,
          'title', p.title,
          'status', 'EXPIRED',
          'agency_whatsapp_number', p.agency_whatsapp_number
        ),
        'addons', '[]'::jsonb,
        'milestones', '[]'::jsonb
      )
    ELSE
      jsonb_build_object(
        'proposal', jsonb_build_object(
          'id', p.id,
          'dp_invoice_id', p.dp_invoice_id,
          'client_signature_path', CASE
            WHEN p.status IN ('APPROVED', 'PAID') AND p.client_signature_url IS NOT NULL
            THEN 'signatures/' || p.token::text || '/signature.png'
            ELSE NULL
          END,
          'token', p.token,
          'title', p.title,
          'client_name', p.client_name,
          'client_company', p.client_company,
          'project_summary', p.project_summary,
          'base_price', p.base_price,
          'dp_percentage', p.dp_percentage,
          'status', p.status,
          'total_amount', p.total_amount,
          'dp_amount', p.dp_amount,
          'approved_at', p.approved_at,
          'created_at', p.created_at,
          'expires_at', CASE WHEN p.status = 'SENT' THEN p.expires_at END,
          'agency_whatsapp_number', p.agency_whatsapp_number
        ),
        'addons', COALESCE((
          SELECT jsonb_agg(to_jsonb(a) ORDER BY a.created_at)
          FROM public.proposal_addons AS a
          WHERE a.proposal_id = p.id
        ), '[]'::jsonb),
        'milestones', COALESCE((
          SELECT jsonb_agg(to_jsonb(m) ORDER BY m.sort_order, m.created_at)
          FROM public.proposal_milestones AS m
          WHERE m.proposal_id = p.id
        ), '[]'::jsonb)
      )
  END
  FROM public.proposals AS p
  WHERE p.token = p_token
    AND p.status IN ('SENT', 'APPROVED', 'PAID', 'EXPIRED')
  LIMIT 1;
$$;

-- Signature images stay readable once the proposal moves on to PAID.
CREATE OR REPLACE FUNCTION public.can_read_approved_proposal_signature(p_token uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.proposals AS p
    WHERE p.token = p_token
      AND p.status IN ('APPROVED', 'PAID')
      AND p.client_signature_url IS NOT NULL
  );
$$;

-- No signature uploads on an expired link.
CREATE OR REPLACE FUNCTION public.can_upload_proposal_signature(p_token uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.proposals AS p
    WHERE p.token = p_token
      AND p.status = 'SENT'
      AND (p.expires_at IS NULL OR p.expires_at > now())
  );
$$;

-- ---------------------------------------------------------------------------
-- 3. respond_to_proposal: refuse expired links (keeps the 0031 signature check)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.respond_to_proposal(
  p_token uuid,
  p_response text,
  p_selected_addon_ids uuid[],
  p_signature_url text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_proposal public.proposals%ROWTYPE;
  v_invoice_id uuid;
  v_total_amount numeric;
BEGIN
  SELECT *
  INTO v_proposal
  FROM public.proposals
  WHERE token = p_token
    AND status = 'SENT'
    AND (expires_at IS NULL OR expires_at > now())
  FOR UPDATE;

  IF NOT FOUND THEN
    IF EXISTS (
      SELECT 1
      FROM public.proposals
      WHERE token = p_token
        AND (status = 'EXPIRED' OR (status = 'SENT' AND expires_at <= now()))
    ) THEN
      RETURN jsonb_build_object('ok', false, 'invoice_id', NULL, 'reason', 'expired');
    END IF;
    RETURN jsonb_build_object('ok', false, 'invoice_id', NULL);
  END IF;

  IF p_response = 'APPROVED' THEN
    IF p_signature_url IS NULL
      OR p_signature_url !~ ('/proposal-assets/signatures/' || p_token::text || '/signature\.png$')
    THEN
      RAISE EXCEPTION 'A valid proposal signature is required'
        USING ERRCODE = '22023';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM storage.objects AS o
      WHERE o.bucket_id = 'proposal-assets'
        AND o.name = 'signatures/' || p_token::text || '/signature.png'
        AND o.metadata->>'mimetype' = 'image/png'
    ) THEN
      RAISE EXCEPTION 'The signature image was not uploaded. Please sign again and retry.'
        USING ERRCODE = '22023';
    END IF;

    UPDATE public.proposal_addons AS a
    SET is_selected = a.is_required OR a.id = ANY(COALESCE(p_selected_addon_ids, '{}'::uuid[]))
    WHERE a.proposal_id = v_proposal.id;

    SELECT v_proposal.base_price + coalesce(sum(a.price), 0)
    INTO v_total_amount
    FROM public.proposal_addons AS a
    WHERE a.proposal_id = v_proposal.id
      AND a.is_selected = TRUE;

    UPDATE public.proposals
    SET status = 'APPROVED',
        client_signature_url = p_signature_url,
        total_amount = v_total_amount,
        dp_amount = v_total_amount * dp_percentage / 100,
        approved_at = now(),
        updated_at = now()
    WHERE id = v_proposal.id;

    v_invoice_id := public._create_proposal_dp_invoice(v_proposal.id);
  ELSIF p_response = 'REJECTED' THEN
    UPDATE public.proposals
    SET status = 'REJECTED',
        updated_at = now()
    WHERE id = v_proposal.id;
  ELSE
    RAISE EXCEPTION 'Unsupported proposal response'
      USING ERRCODE = '22023';
  END IF;

  RETURN jsonb_build_object('ok', true, 'invoice_id', v_invoice_id);
END;
$$;

-- ---------------------------------------------------------------------------
-- 4. update_proposal: accepts validity_days and revives expired proposals
--    Identical to 0028 apart from validity_days and the revive step.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.update_proposal(
  p_proposal_id uuid,
  p_agency_id uuid,
  p_workspace_id uuid,
  p_payload jsonb,
  p_addons jsonb,
  p_milestones jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_proposal public.proposals%ROWTYPE;
  v_client_id uuid;
  v_bank_id uuid;
  v_base_price numeric;
  v_dp_percentage integer;
  v_validity_days integer;
  v_revive boolean;
  v_total numeric;
  v_addon jsonb;
  v_milestone jsonb;
  v_sort_order integer := 0;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_agency_id THEN
    RAISE EXCEPTION 'Not authorized to edit this proposal'
      USING ERRCODE = '42501';
  END IF;

  SELECT *
  INTO v_proposal
  FROM public.proposals
  WHERE id = p_proposal_id
    AND agency_id = p_agency_id
    AND company_id = p_workspace_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Proposal not found in this workspace';
  END IF;

  IF v_proposal.status IN ('APPROVED', 'PAID') OR v_proposal.dp_invoice_id IS NOT NULL THEN
    RAISE EXCEPTION 'Approved proposals can no longer be edited';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.companies AS c
    WHERE c.id = p_workspace_id
      AND c.deleted_at IS NULL
      AND (c.owner_id = auth.uid() OR public.is_company_member(c.id))
  ) THEN
    RAISE EXCEPTION 'Not authorized to edit proposals in this workspace'
      USING ERRCODE = '42501';
  END IF;

  IF nullif(trim(p_payload->>'title'), '') IS NULL THEN
    RAISE EXCEPTION 'Project title is required'
      USING ERRCODE = '22023';
  END IF;
  IF jsonb_typeof(p_addons) IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_milestones) IS DISTINCT FROM 'array'
  THEN
    RAISE EXCEPTION 'Add-ons and milestones must be arrays'
      USING ERRCODE = '22023';
  END IF;
  IF nullif(trim(p_payload->>'client_name'), '') IS NULL THEN
    RAISE EXCEPTION 'Client name is required'
      USING ERRCODE = '22023';
  END IF;

  v_client_id := nullif(p_payload->>'client_id', '')::uuid;
  v_bank_id := nullif(p_payload->>'payment_bank_account_id', '')::uuid;
  v_base_price := (p_payload->>'base_price')::numeric;
  v_dp_percentage := (p_payload->>'dp_percentage')::integer;
  v_validity_days := coalesce((p_payload->>'validity_days')::integer, v_proposal.validity_days);

  IF v_client_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.clients
    WHERE id = v_client_id AND company_id = p_workspace_id
  ) THEN
    RAISE EXCEPTION 'Select a client from this workspace'
      USING ERRCODE = '22023';
  END IF;
  IF v_bank_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.bank_accounts
    WHERE id = v_bank_id AND company_id = p_workspace_id
  ) THEN
    RAISE EXCEPTION 'Select a bank account from this workspace'
      USING ERRCODE = '22023';
  END IF;
  IF v_base_price IS NULL
    OR v_dp_percentage IS NULL
    OR v_base_price < 0
    OR v_dp_percentage < 1
    OR v_dp_percentage > 100
  THEN
    RAISE EXCEPTION 'Invalid base price or down-payment percentage'
      USING ERRCODE = '22023';
  END IF;
  IF v_validity_days < 1 OR v_validity_days > 365 THEN
    RAISE EXCEPTION 'Link validity must be between 1 and 365 days'
      USING ERRCODE = '22023';
  END IF;

  v_revive := v_proposal.status = 'EXPIRED'
    OR (v_proposal.status = 'SENT' AND v_proposal.expires_at <= now());

  v_total := v_base_price;
  FOR v_addon IN SELECT value FROM jsonb_array_elements(p_addons)
  LOOP
    IF nullif(trim(v_addon->>'title'), '') IS NULL THEN
      RAISE EXCEPTION 'Add-on title is required'
        USING ERRCODE = '22023';
    END IF;
    IF (v_addon->>'price') IS NULL OR (v_addon->>'price')::numeric < 0 THEN
      RAISE EXCEPTION 'Add-on price must be a valid non-negative amount'
        USING ERRCODE = '22023';
    END IF;
    IF coalesce((v_addon->>'is_required')::boolean, false) THEN
      v_total := v_total + greatest(0, (v_addon->>'price')::numeric);
    END IF;
  END LOOP;

  UPDATE public.proposals
  SET client_id = v_client_id,
      title = trim(p_payload->>'title'),
      client_name = trim(p_payload->>'client_name'),
      client_company = nullif(trim(p_payload->>'client_company'), ''),
      client_email = trim(coalesce(p_payload->>'client_email', '')),
      project_summary = nullif(trim(p_payload->>'project_summary'), ''),
      base_price = v_base_price,
      dp_percentage = v_dp_percentage,
      validity_days = v_validity_days,
      status = CASE WHEN v_revive THEN 'SENT'::proposal_status ELSE status END,
      sent_at = CASE WHEN v_revive THEN now() ELSE sent_at END,
      payment_bank_account_id = v_bank_id,
      payment_bank_name = p_payload->>'payment_bank_name',
      payment_account_number = p_payload->>'payment_account_number',
      payment_account_holder = p_payload->>'payment_account_holder',
      agency_whatsapp_number = p_payload->>'agency_whatsapp_number',
      total_amount = v_total,
      dp_amount = v_total * v_dp_percentage / 100,
      updated_at = now()
  WHERE id = p_proposal_id;

  DELETE FROM public.proposal_addons WHERE proposal_id = p_proposal_id;
  FOR v_addon IN SELECT value FROM jsonb_array_elements(p_addons)
  LOOP
    INSERT INTO public.proposal_addons (
      proposal_id, title, description, price, is_required, is_selected
    )
    VALUES (
      p_proposal_id,
      trim(v_addon->>'title'),
      nullif(trim(v_addon->>'description'), ''),
      greatest(0, (v_addon->>'price')::numeric),
      coalesce((v_addon->>'is_required')::boolean, false),
      coalesce((v_addon->>'is_required')::boolean, false)
    );
  END LOOP;

  DELETE FROM public.proposal_milestones WHERE proposal_id = p_proposal_id;
  FOR v_milestone IN SELECT value FROM jsonb_array_elements(p_milestones)
  LOOP
    IF nullif(trim(v_milestone->>'title'), '') IS NULL THEN
      RAISE EXCEPTION 'Milestone title is required'
        USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.proposal_milestones (proposal_id, title, description, sort_order)
    VALUES (
      p_proposal_id,
      trim(v_milestone->>'title'),
      nullif(trim(v_milestone->>'description'), ''),
      v_sort_order
    );
    v_sort_order := v_sort_order + 1;
  END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- 5. Hourly job that writes EXPIRED (reads above are already exact)
-- ---------------------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;

SELECT cron.schedule(
  'billfolio-expire-proposals',
  '7 * * * *',
  $cron$
    UPDATE public.proposals
    SET status = 'EXPIRED',
        updated_at = now()
    WHERE status = 'SENT'
      AND expires_at <= now();
  $cron$
);

-- ---------------------------------------------------------------------------
-- 6. Proposal becomes PAID when its DP invoice is paid
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mark_proposal_paid_from_invoice()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE public.proposals
  SET status = 'PAID',
      updated_at = now()
  WHERE dp_invoice_id = NEW.id
    AND status = 'APPROVED';
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.mark_proposal_paid_from_invoice() FROM PUBLIC;

DROP TRIGGER IF EXISTS invoices_mark_proposal_paid ON public.invoices;
CREATE TRIGGER invoices_mark_proposal_paid
  AFTER UPDATE OF status ON public.invoices
  FOR EACH ROW
  WHEN (NEW.status = 'PAID' AND OLD.status IS DISTINCT FROM 'PAID')
  EXECUTE FUNCTION public.mark_proposal_paid_from_invoice();

-- Proposals whose DP invoice was already paid before this migration.
UPDATE public.proposals AS p
SET status = 'PAID',
    updated_at = now()
FROM public.invoices AS i
WHERE i.id = p.dp_invoice_id
  AND i.status = 'PAID'
  AND p.status = 'APPROVED';

-- ---------------------------------------------------------------------------
-- 7. Paid invoices are final
--    pg_trigger_depth() > 1 means the change comes from a foreign-key cascade
--    (deleting a client, bank account or company), which stays allowed.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.lock_paid_invoice()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF OLD.status <> 'PAID' OR pg_trigger_depth() > 1 THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'A paid invoice cannot be deleted.'
      USING ERRCODE = 'check_violation';
  END IF;

  IF ROW(
       NEW.status, NEW.paid_at, NEW.number, NEW.company_id, NEW.client_id,
       NEW.client_snapshot, NEW.project_name, NEW.invoice_date, NEW.due_date,
       NEW.items, NEW.tax_rate, NEW.discount, NEW.subtotal, NEW.tax_amount,
       NEW.grand_total, NEW.bank_account_id, NEW.bank_snapshot
     ) IS DISTINCT FROM ROW(
       OLD.status, OLD.paid_at, OLD.number, OLD.company_id, OLD.client_id,
       OLD.client_snapshot, OLD.project_name, OLD.invoice_date, OLD.due_date,
       OLD.items, OLD.tax_rate, OLD.discount, OLD.subtotal, OLD.tax_amount,
       OLD.grand_total, OLD.bank_account_id, OLD.bank_snapshot
     )
  THEN
    RAISE EXCEPTION 'This invoice is paid and can no longer be changed.'
      USING ERRCODE = 'check_violation';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS invoices_lock_paid ON public.invoices;
CREATE TRIGGER invoices_lock_paid
  BEFORE UPDATE OR DELETE ON public.invoices
  FOR EACH ROW
  EXECUTE FUNCTION public.lock_paid_invoice();

-- ---------------------------------------------------------------------------
-- 8. get_public_invoice also returns payment_reported_at
--    Without it the public page forgot a reported transfer on reload and offered
--    "Report a bank transfer" again. Identical to the live definition otherwise.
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
-- Rollback (manual):
--   SELECT cron.unschedule('billfolio-expire-proposals');
--   DROP TRIGGER IF EXISTS invoices_lock_paid ON public.invoices;
--   DROP FUNCTION IF EXISTS public.lock_paid_invoice();
--   DROP TRIGGER IF EXISTS invoices_mark_proposal_paid ON public.invoices;
--   DROP FUNCTION IF EXISTS public.mark_proposal_paid_from_invoice();
--   DROP TRIGGER IF EXISTS proposals_track_expiry ON public.proposals;
--   DROP FUNCTION IF EXISTS public.track_proposal_expiry();
--   UPDATE public.proposals SET status = 'APPROVED' WHERE status = 'PAID';
--   UPDATE public.proposals SET status = 'SENT' WHERE status = 'EXPIRED';
--   re-run get_public_invoice (0027), get_public_proposal (0030), respond_to_proposal (0031),
--   update_proposal (0028), can_read_approved_proposal_signature (0027) and
--   can_upload_proposal_signature (0022);
--   ALTER TABLE public.proposals DROP CONSTRAINT IF EXISTS proposals_validity_days_range,
--     DROP COLUMN IF EXISTS expires_at, DROP COLUMN IF EXISTS sent_at,
--     DROP COLUMN IF EXISTS validity_days;
-- ---------------------------------------------------------------------------
