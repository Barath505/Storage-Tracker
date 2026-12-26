# Research and design notes

## Changes inspired by earlier research

| Research | Previous limitation in Storage Tracker | Current behavior |
|---|---|---|
| [Lifestreams, Freeman and Gelernter](https://static.aminer.org/pdf/PDF/001/064/968/lifestreams_a_storage_model_for_personal_data.pdf) | Activity was a list without a way to narrow it by time or path. | Search activity and filter by date. Compare two saved scans from the same folder. |
| [Reducing Storage Management Costs via Informed User-Based Policies, Zadok and colleagues](https://www.fsl.cs.sunysb.edu/docs/equota-policy/policy.pdf) | Review hints used a fixed age and there was no saved keep preference. | Choose an age threshold, mark files to keep, and copy selected files to an archive folder. Cleanup remains a separate manual action. |
| [User Experiments with Tree Visualization Systems, Kobsa, 2004](https://ics.uci.edu/~kobsa/papers/2004-InfoVis-kobsa.pdf) | The map and file list offered limited ways to examine changes over time. | Compare scans alongside the folder tree and search the activity history. |
| [How users organize electronic files on their workstations, 2007](https://informationr.net/ir/12-2/paper293.html) | Cleanup suggestions were mixed into the large file list. | A review queue groups files that may deserve attention and remembers keep marks. |

The scanner now keeps a bounded list of the largest files and adds folder totals from children to parents after traversal. This reduces work on the file list and avoids walking the ancestor chain for every file. Actual speed depends on the drive and folder contents. No performance benchmark has been run.

## Remaining limits

- The papers describe research ideas and usability findings. They do not establish that all these systems were abandoned because users found them difficult.
- Suggestions cover the 300 largest files from the latest scan. They cannot determine whether a file is important. Keep marks are tied to paths.
- Archive copying does not remove the original or free space. Verify the copy before considering any cleanup.
- Comparisons show folders included in both saved summaries. Summaries contain up to 100 folders and can overlap. Older snapshots may contain totals only.
- Drive explanations use observed file changes and folder names as clues. Activity can be missed while the app is closed, outside watched folders, or during busy periods.
- App ownership and file importance remain uncertain. Scan access and available Windows metadata also limit results.

