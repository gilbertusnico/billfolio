import { getInvoiceBadgeLabel, type InvoiceViewState } from "../lib/format";

const STYLES: Record<string, string> = {
  PAID: "bg-emerald-100 text-emerald-700",
  PENDING: "bg-amber-100 text-amber-700",
  OVERDUE: "bg-rose-100 text-rose-700",
  DRAFT: "bg-slate-100 text-slate-600",
  FAILED: "bg-rose-100 text-rose-700",
  PAYMENT_REPORTED: "bg-violet-100 text-violet-700",
  VOID: "bg-slate-200 text-slate-500 line-through decoration-slate-400",
};

export default function StatusBadge({ status }: { status: string }) {
  const normalized = (status as InvoiceViewState | string) || "PENDING";
  return (
    <span
      className={`inline-flex items-center rounded-full px-2.5 py-1 text-xs font-semibold shadow-clay-chip ${STYLES[normalized] ?? STYLES.DRAFT}`}
    >
      {getInvoiceBadgeLabel(normalized)}
    </span>
  );
}

export type { InvoiceStatus } from "../types";