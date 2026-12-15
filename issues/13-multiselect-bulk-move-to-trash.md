# 13: Multi-select bulk Move to Trash and completion UX

**What to build:** Enable multi-selection in the Files outline and bulk Move to Trash with a clear progress flow, completion confirmation, and Reveal in Trash. Network-volume destructive deletes warn with the item count and require explicit confirmation. The model applies the operation as one batch.

**Blocked by:** 04 — Background initial scan with progress and cancel; 12 — Incremental UI updates for delete and refresh.

**Status:** ready-for-agent

- [ ] The Files outline supports extended multi-selection; Move to Trash is enabled only for valid non-root/non-special selections; treemap selection stays single-item.
- [ ] Bulk Move to Trash runs off-main with a progress sheet summarizing count/current item; partial failures report succeeded and failed items.
- [ ] Successful completion updates the tree, kind statistics, selection, and views in one batch; a completion confirmation offers Reveal in Trash.
- [ ] Network-volume deletions show a destructive confirmation naming the item count and only proceed after explicit confirmation.
- [ ] Model tests cover batch delete/trash state, stats, and selection; manual smoke verifies multi-selection, progress, completion, and Reveal in Trash.
