import { useLayoutEffect, useRef, useState, type ReactNode } from "react";

// Keep the preview in step with ExpandableChatMessage in TaskifyWatchShared. Phones, Mac and web
// use the same 420px cap and compact inline control; the Watch uses a shorter preview and label.
const PREVIEW_HEIGHT = 420;

/**
 * A long reply opens as a top-aligned preview with a fade and a Show more button. The complete
 * reply stays in the DOM and only its viewport is clipped, so formatting, links and approvals
 * keep their normal behavior. Short replies have no control. This is presentation state only.
 */
export function ExpandableChatMessage({ children }: { children: ReactNode }) {
  const rootRef = useRef<HTMLDivElement>(null);
  const contentRef = useRef<HTMLDivElement>(null);
  const restoreScrollTopRef = useRef<number | null>(null);
  const [isLong, setIsLong] = useState(false);
  const [isExpanded, setIsExpanded] = useState(false);

  useLayoutEffect(() => {
    const root = rootRef.current;
    const content = contentRef.current;
    if (!root || !content) return;
    // scrollHeight is the complete reply even while the preview's max-height clips it.
    const measure = () => setIsLong(content.scrollHeight > PREVIEW_HEIGHT);
    measure();
    const fonts = document.fonts;
    let cancelled = false;
    if (fonts) {
      void fonts.ready.then(() => {
        if (!cancelled) measure();
      });
    }
    if (typeof ResizeObserver === "undefined") {
      window.addEventListener("resize", measure);
      return () => {
        cancelled = true;
        window.removeEventListener("resize", measure);
      };
    }
    const observer = new ResizeObserver(measure);
    observer.observe(root);
    observer.observe(content);
    return () => {
      cancelled = true;
      observer.disconnect();
    };
  }, []);

  useLayoutEffect(() => {
    const scrollTop = restoreScrollTopRef.current;
    const scroller = rootRef.current?.closest<HTMLElement>(".chat-conversation__messages");
    if (scrollTop === null || !scroller) return;
    restoreScrollTopRef.current = null;
    // Expanding extends below the preview and collapsing removes height below its top. Retaining
    // the scroll offset keeps the bubble anchored where the reader tapped the control.
    scroller.scrollTop = scrollTop;
  }, [isExpanded]);

  const toggleExpanded = () => {
    restoreScrollTopRef.current =
      rootRef.current?.closest<HTMLElement>(".chat-conversation__messages")?.scrollTop ?? null;
    setIsExpanded((expanded) => !expanded);
  };

  if (!isLong) {
    return (
      <div ref={rootRef} className="chat-message__expandable">
        <div ref={contentRef} className="chat-message__expandable-content">{children}</div>
      </div>
    );
  }

  return (
    <div
      ref={rootRef}
      className={`chat-message__expandable chat-message__expandable--long${isExpanded ? " chat-message__expandable--expanded" : ""}`}
    >
      <div ref={contentRef} className="chat-message__expandable-content">{children}</div>
      <button
        type="button"
        className="chat-message__toggle pressable"
        aria-expanded={isExpanded}
        onClick={toggleExpanded}
      >
        {isExpanded ? "Show less" : "Show more"}
      </button>
    </div>
  );
}
