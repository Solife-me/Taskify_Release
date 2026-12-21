import type { Event } from "nostr-tools";
export function mountCall(root: HTMLElement, options: {
  endpoint: string;
  bot: string;
  account: string;
  sign(content: string): Event;
  verify(event: Event): boolean;
  dismiss(): void;
  name?: string;
  resize?(compact: boolean): void;
}): () => void;
