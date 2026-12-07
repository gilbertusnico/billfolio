-- 0031: Approving a proposal requires a real uploaded signature (SIT finding CP-13x)
--
-- respond_to_proposal only pattern-matched p_signature_url, so an approval could be
-- recorded with a URL that pointed at nothing (or at another host). The approval now
-- also requires the signature object to exist in the proposal-assets bucket at
-- signatures/<token>/signature.png and to be a PNG image.
--
-- Unchanged on purpose:
--   * Anyone holding the link can still approve (decision 2026-12-07).
--   * Storage policies: uploads/overwrites are only allowed while the proposal is SENT
--     and there is no delete policy, so the image is frozen once approved.
--
-- Identical to the live definition (migration 0022) apart from the storage check.

BEGIN;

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
  FOR UPDATE;

  IF NOT FOUND THEN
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

COMMIT;

-- Rollback (manual): re-run respond_to_proposal from 0022, which lacks the
-- storage.objects check.
