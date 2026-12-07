import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";

/**
 * App-wide tooltip layer. Mount once; any element with `data-tooltip="…"` gets a
 * styled tooltip on mouse hover or keyboard focus (replaces the browser's native
 * `title` bubble). Optional `data-tooltip-side="right"` for vertical menus.
 *
 * Rendered in a portal with fixed positioning, so it is never clipped by an
 * `overflow-hidden` card or table. Hidden on touch (no hover there); the element's
 * aria-label remains its accessible name, so the bubble itself is aria-hidden.
 */

type Side = "top" | "bottom" | "right";

interface TipState {
  text: string;
  target: HTMLElement;
  preferred: Side;
}

interface Placement {
  left: number;
  top: number;
  side: Side;
  arrow: number; // arrow offset along the tooltip edge, in px
}

const GAP = 8;
const MARGIN = 8;

function findTarget(node: EventTarget | null): HTMLElement | null {
  if (!(node instanceof Element)) return null;
  const el = node.closest<HTMLElement>("[data-tooltip]");
  return el && el.dataset.tooltip ? el : null;
}

function place(target: DOMRect, tip: DOMRect, preferred: Side): Placement {
  const vw = window.innerWidth;
  const vh = window.innerHeight;

  if (preferred === "right" && target.right + GAP + tip.width + MARGIN <= vw) {
    const top = Math.min(Math.max(target.top + target.height / 2 - tip.height / 2, MARGIN), vh - tip.height - MARGIN);
    return { left: target.right + GAP, top, side: "right", arrow: target.top + target.height / 2 - top };
  }

  const fitsAbove = target.top - GAP - tip.height >= MARGIN;
  const side: Side = preferred === "bottom" || !fitsAbove ? "bottom" : "top";
  const centerX = target.left + target.width / 2;
  const left = Math.min(Math.max(centerX - tip.width / 2, MARGIN), vw - tip.width - MARGIN);
  const top = side === "top" ? target.top - GAP - tip.height : target.bottom + GAP;
  return { left, top, side, arrow: centerX - left };
}

export default function TooltipLayer() {
  const [tip, setTip] = useState<TipState | null>(null);
  const [placement, setPlacement] = useState<Placement | null>(null);
  const bubbleRef = useRef<HTMLDivElement>(null);
  const tipRef = useRef<TipState | null>(null);
  tipRef.current = tip;

  useEffect(() => {
    const show = (target: HTMLElement) => {
      const text = target.dataset.tooltip ?? "";
      if (!text) return;
      const preferred = (target.dataset.tooltipSide as Side | undefined) ?? "top";
      setPlacement(null);
      setTip({ text, target, preferred });
    };
    const hide = () => setTip(null);

    const onPointerOver = (event: PointerEvent) => {
      if (event.pointerType === "touch") return;
      const target = findTarget(event.target);
      if (target && target !== tipRef.current?.target) show(target);
    };
    const onPointerOut = (event: PointerEvent) => {
      const current = tipRef.current?.target;
      if (!current) return;
      const next = event.relatedTarget;
      if (next instanceof Node && current.contains(next)) return;
      hide();
    };
    const onFocusIn = (event: FocusEvent) => {
      const target = findTarget(event.target);
      if (target && target.matches(":focus-visible")) show(target);
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") hide();
    };

    document.addEventListener("pointerover", onPointerOver);
    document.addEventListener("pointerout", onPointerOut);
    document.addEventListener("pointerdown", hide, true);
    document.addEventListener("focusin", onFocusIn);
    document.addEventListener("focusout", hide);
    document.addEventListener("keydown", onKeyDown);
    window.addEventListener("scroll", hide, true);
    window.addEventListener("resize", hide);
    return () => {
      document.removeEventListener("pointerover", onPointerOver);
      document.removeEventListener("pointerout", onPointerOut);
      document.removeEventListener("pointerdown", hide, true);
      document.removeEventListener("focusin", onFocusIn);
      document.removeEventListener("focusout", hide);
      document.removeEventListener("keydown", onKeyDown);
      window.removeEventListener("scroll", hide, true);
      window.removeEventListener("resize", hide);
    };
  }, []);

  // Measure the rendered bubble, then position it next to its target.
  useLayoutEffect(() => {
    if (!tip || !bubbleRef.current) return;
    if (!tip.target.isConnected) {
      setTip(null);
      return;
    }
    setPlacement(place(tip.target.getBoundingClientRect(), bubbleRef.current.getBoundingClientRect(), tip.preferred));
  }, [tip]);

  if (!tip) return null;

  const side = placement?.side ?? "top";
  const arrowStyle =
    side === "right"
      ? { left: -4, top: (placement?.arrow ?? 0) - 4 }
      : side === "top"
        ? { bottom: -4, left: (placement?.arrow ?? 0) - 4 }
        : { top: -4, left: (placement?.arrow ?? 0) - 4 };

  return createPortal(
    <div
      ref={bubbleRef}
      aria-hidden
      data-side={side}
      className={`clay-tooltip pointer-events-none fixed z-[100] max-w-xs rounded-xl bg-slate-900 px-2.5 py-1.5 text-xs font-semibold leading-snug text-white shadow-clay-dark print:hidden ${
        placement ? "clay-tooltip-in" : "invisible"
      }`}
      style={{ left: placement?.left ?? 0, top: placement?.top ?? 0 }}
    >
      {tip.text}
      <span aria-hidden className="absolute h-2 w-2 rotate-45 bg-slate-900" style={arrowStyle} />
    </div>,
    document.body
  );
}
