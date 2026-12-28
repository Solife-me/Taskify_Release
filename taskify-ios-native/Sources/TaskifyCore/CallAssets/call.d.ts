import type { Event } from "nostr-tools";

type CallHost = {
  endpoint: string;
  account: string;
  sign(content: string): Event | Promise<Event>;
  verify(event: Event): boolean;
  dismiss(): void;
  resize?(compact: boolean): void;
};

export function mountCall(root: HTMLElement, options: CallHost & {
  bot: string;
  peer?: boolean;
  name?: string;
}): () => void;

export function listenForCalls(root: HTMLElement, options: CallHost & {
  auth(nonce: string): Promise<Event>;
  present(peer: string): string | null;
}): () => void;
