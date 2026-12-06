import type { ButtonHTMLAttributes, ReactNode } from "react";
import { Link } from "react-router-dom";

export type ButtonVariant = "primary" | "secondary" | "danger" | "ghost";

interface ButtonProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  variant?: ButtonVariant;
  children: ReactNode;
}

const BASE =
  "inline-flex cursor-pointer select-none items-center justify-center gap-2 rounded-xl px-4 py-2.5 text-sm font-semibold transition-all duration-300 ease-in-out focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-600 active:translate-y-px active:shadow-clay-pressed disabled:pointer-events-none disabled:opacity-50";

const VARIANTS: Record<ButtonVariant, string> = {
  primary:
    "bg-blue-600 text-white shadow-clay-primary hover:-translate-y-0.5 hover:bg-blue-700",
  secondary:
    "bg-white text-slate-700 shadow-clay-btn hover:-translate-y-0.5 hover:text-slate-900",
  danger:
    "bg-rose-50 text-rose-700 shadow-clay-btn hover:-translate-y-0.5 hover:bg-rose-100",
  ghost: "text-slate-600 hover:bg-slate-100 hover:text-slate-900",
};

export default function Button({ variant = "primary", className = "", children, ...rest }: ButtonProps) {
  return (
    <button className={`${BASE} ${VARIANTS[variant]} ${className}`} {...rest}>
      {children}
    </button>
  );
}

interface ButtonLinkProps {
  to: string;
  variant?: ButtonVariant;
  className?: string;
  "aria-label"?: string;
  children: ReactNode;
}

export function ButtonLink({
  to,
  variant = "primary",
  className = "",
  "aria-label": ariaLabel,
  children,
}: ButtonLinkProps) {
  return (
    <Link
      to={to}
      aria-label={ariaLabel}
      className={`${BASE} ${VARIANTS[variant]} ${className}`}
    >
      {children}
    </Link>
  );
}