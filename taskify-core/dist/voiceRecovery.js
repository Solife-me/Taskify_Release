/**
 * Conservative recovery when the voice model cannot return usable tasks.
 * These titles are review suggestions only. They preserve spoken timing and
 * never resolve dates, reminders, or board routing.
 */
export function voiceRecoveryTaskTitles(text) {
    const input = text.trim();
    if (!input)
        return [];
    if (/\b(?:scratch that|never mind|nevermind|cancel that|forget (?:it|that))\b/i.test(input))
        return [];
    // Dictation often has no sentence punctuation. Mark explicit requests and
    // the end of common passive chores so adjacent subjects stay with their verbs.
    const request = /\b(?:and\s+)?(?:then\s+)?(?:(?:i|we)\s+(?:also\s+)?(?:need|have)\s+to|remind me to)\s+/gi;
    const passive = /\b((?:needs?\s+)?to\s+be\s+[\p{L}']+(?:\s+(?:up|away|out|off|down|inside|outside|in place))?)\b/giu;
    const marked = input
        .replace(request, "\n>")
        .replace(passive, "$1\n");
    const lines = marked.split(/\r?\n/);
    const seen = new Set();
    const titles = [];
    for (const line of lines) {
        let title = line.trim();
        if (title.startsWith(">")) {
            title = title.slice(1);
        }
        else if (passive.test(title)) {
            passive.lastIndex = 0;
            title = title
                .replace(/^.*\bstart (?:talking|recording)\s+/i, "")
                .replace(/^(?:(?:and|then)\s+)+/i, "");
        }
        else {
            passive.lastIndex = 0;
            continue;
        }
        passive.lastIndex = 0;
        title = title.replace(/^[\s.,!?:;]+|[\s.,!?:;]+$/g, "");
        if (!title || title.length > 300)
            continue;
        const key = title.toLocaleLowerCase();
        if (seen.has(key))
            continue;
        seen.add(key);
        titles.push(title);
    }
    return titles;
}
