-- 0030: Proposal hardening
--
-- 1. Public proposal links only resolve for SENT and APPROVED proposals.
--    DRAFT, REJECTED, PAID and EXPIRED tokens now return NULL, which the client
--    page already renders as "Proposal unavailable".
-- 2. Server-side validation that previously lived only in the React builder, so a
--    direct API call can no longer store blank titles, out-of-range DP, negative
--    prices or malformed client emails.
-- 3. A proposal must be created with a client, and that client must belong to the
--    proposal's workspace (closes cross-workspace client_id on insert).
--
-- Approval without identity verification is intentionally unchanged (decision 2026-12-07).
-- Existing data was checked on 2026-12-07: no row violates the constraints below.

BEGIN;

-- ---------------------------------------------------------------------------
-- 1. get_public_proposal: SENT / APPROVED only
--    Identical to the 0027 definition apart from the status filter.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_public_proposal(p_token uuid)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT jsonb_build_object(
    'proposal', jsonb_build_object(
      'id', p.id,
      'dp_invoice_id', p.dp_invoice_id,
      'client_signature_path', CASE
        WHEN p.status = 'APPROVED' AND p.client_signature_url IS NOT NULL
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
      'created_at', p.created_at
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
  FROM public.proposals AS p
  WHERE p.token = p_token
    AND p.status IN ('SENT', 'APPROVED')
  LIMIT 1;
$$;

-- ---------------------------------------------------------------------------
-- 2. Column-level validation
--    Email pattern mirrors validateProposal() in src/lib/proposal.ts.
-- ---------------------------------------------------------------------------
ALTER TABLE public.proposals
  DROP CONSTRAINT IF EXISTS proposals_title_not_blank,
  DROP CONSTRAINT IF EXISTS proposals_client_name_not_blank,
  DROP CONSTRAINT IF EXISTS proposals_client_email_format,
  DROP CONSTRAINT IF EXISTS proposals_dp_percentage_range,
  DROP CONSTRAINT IF EXISTS proposals_base_price_non_negative,
  DROP CONSTRAINT IF EXISTS proposals_totals_non_negative;

ALTER TABLE public.proposals
  ADD CONSTRAINT proposals_title_not_blank CHECK (btrim(title) <> ''),
  ADD CONSTRAINT proposals_client_name_not_blank CHECK (btrim(client_name) <> ''),
  ADD CONSTRAINT proposals_client_email_format
    CHECK (client_email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]{2,}$'),
  ADD CONSTRAINT proposals_dp_percentage_range CHECK (dp_percentage BETWEEN 1 AND 100),
  ADD CONSTRAINT proposals_base_price_non_negative CHECK (base_price >= 0),
  ADD CONSTRAINT proposals_totals_non_negative
    CHECK (COALESCE(total_amount, 0) >= 0 AND COALESCE(dp_amount, 0) >= 0);

ALTER TABLE public.proposal_addons
  DROP CONSTRAINT IF EXISTS proposal_addons_title_not_blank,
  DROP CONSTRAINT IF EXISTS proposal_addons_price_non_negative;

ALTER TABLE public.proposal_addons
  ADD CONSTRAINT proposal_addons_title_not_blank CHECK (btrim(title) <> ''),
  ADD CONSTRAINT proposal_addons_price_non_negative CHECK (price >= 0);

ALTER TABLE public.proposal_milestones
  DROP CONSTRAINT IF EXISTS proposal_milestones_title_not_blank;

ALTER TABLE public.proposal_milestones
  ADD CONSTRAINT proposal_milestones_title_not_blank CHECK (btrim(title) <> '');

-- ---------------------------------------------------------------------------
-- 3. Client required on create, and it must belong to the proposal's workspace
--
--    Enforced in a trigger rather than NOT NULL / a column CHECK because
--    proposals.client_id and proposals.company_id are ON DELETE SET NULL:
--    a column constraint would make deleting a client or a company fail.
--    Hence: client required only on INSERT, and the workspace match is skipped
--    when either side has been nulled by such a cascade.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.validate_proposal_client()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'INSERT' AND NEW.client_id IS NULL THEN
    RAISE EXCEPTION 'A proposal must be created for a client.'
      USING ERRCODE = 'check_violation';
  END IF;

  IF NEW.client_id IS NOT NULL AND NEW.company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.clients AS c
    WHERE c.id = NEW.client_id
      AND c.company_id = NEW.company_id
  ) THEN
    RAISE EXCEPTION 'The selected client does not belong to this workspace.'
      USING ERRCODE = 'check_violation';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.validate_proposal_client() FROM PUBLIC;

DROP TRIGGER IF EXISTS proposals_validate_client ON public.proposals;
CREATE TRIGGER proposals_validate_client
  BEFORE INSERT OR UPDATE OF client_id, company_id ON public.proposals
  FOR EACH ROW
  EXECUTE FUNCTION public.validate_proposal_client();

COMMIT;

-- ---------------------------------------------------------------------------
-- Rollback (manual):
--   DROP TRIGGER IF EXISTS proposals_validate_client ON public.proposals;
--   DROP FUNCTION IF EXISTS public.validate_proposal_client();
--   ALTER TABLE public.proposals
--     DROP CONSTRAINT IF EXISTS proposals_title_not_blank,
--     DROP CONSTRAINT IF EXISTS proposals_client_name_not_blank,
--     DROP CONSTRAINT IF EXISTS proposals_client_email_format,
--     DROP CONSTRAINT IF EXISTS proposals_dp_percentage_range,
--     DROP CONSTRAINT IF EXISTS proposals_base_price_non_negative,
--     DROP CONSTRAINT IF EXISTS proposals_totals_non_negative;
--   ALTER TABLE public.proposal_addons
--     DROP CONSTRAINT IF EXISTS proposal_addons_title_not_blank,
--     DROP CONSTRAINT IF EXISTS proposal_addons_price_non_negative;
--   ALTER TABLE public.proposal_milestones
--     DROP CONSTRAINT IF EXISTS proposal_milestones_title_not_blank;
--   then re-run get_public_proposal from 0027 (it has no status filter).
-- ---------------------------------------------------------------------------
