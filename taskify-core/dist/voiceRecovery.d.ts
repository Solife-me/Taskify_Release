/**
 * Conservative recovery when the voice model cannot return usable tasks.
 * These titles are review suggestions only. They preserve spoken timing and
 * never resolve dates, reminders, or board routing.
 */
export declare function voiceRecoveryTaskTitles(text: string): string[];
