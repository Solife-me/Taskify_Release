import { useLayoutEffect, type RefObject } from "react";

type Props = {
  inputRef: RefObject<HTMLTextAreaElement | null>;
  value: string;
  onFocus: () => void;
  onChange: (value: string) => void;
  onFiles: (files: File[]) => void;
  onSend: () => void;
};

export function ChatDraftInput({ inputRef, value, onFocus, onChange, onFiles, onSend }: Props) {
  useLayoutEffect(() => {
    const input = inputRef.current;
    if (!input) return;
    input.style.height = "auto";
    input.style.height = input.scrollHeight + 2 + "px";
  }, [value, inputRef]);

  return <textarea
    rows={1}
    ref={inputRef}
    className="chat-compose__input"
    placeholder="Message"
    value={value}
    onFocus={onFocus}
    onChange={event => onChange(event.target.value)}
    onPaste={event => {
      const files = Array.from(event.clipboardData.files);
      if (!files.length) return;
      event.preventDefault();
      if (window.confirm("Send " + files.map(file => file.name).join(", ") + " to this chat?")) onFiles(files);
    }}
    onKeyDown={event => {
      if (event.key !== "Enter" || event.nativeEvent.isComposing || event.shiftKey || !value.trim()) return;
      event.preventDefault();
      onSend();
    }}
  />;
}
