// The benchmark embeds this function in each page. Keep it self-contained.
export async function videoRtpCounters(peer, type, fields) {
    const rows = [];
    let timer;
    try {
        const report = await Promise.race([
            peer.getStats?.(),
            new Promise((resolve) => { timer = setTimeout(() => resolve(null), 1000); }),
        ]);
        report?.forEach((row) => {
            if (row.type === type && row.kind === "video") rows.push(row);
        });
    } catch {
        // Playback measurements are still useful if stats collection fails.
        rows.length = 0;
    } finally {
        clearTimeout(timer);
    }

    // A sum over only some streams would undercount. A reported zero is valid.
    const totals = {};
    for (const field of fields) {
        totals[field] = rows.length && rows.every((row) => Number.isFinite(row[field]))
            ? rows.reduce((sum, row) => sum + row[field], 0)
            : null;
    }
    return totals;
}
