# Review results, 2026-12-27

Reviewed: the tool, the tests, the guide, the driver (disassembly) and the RAMDisk GUI (decompiled). The live disk, image and
registry were only read. **Status of the fixed version: see "Test status" at the end.**

## Will an 8 GiB image load?

| Question | Answer | Evidence |
|---|---|---|
| Does the driver reject a wrong image safely? | Yes | A size or magic mismatch sets status 4 (`0x6545`). Start aborts (`0xe996`), and save and background update stop (`0x3ecf`, `0x4ed3`). The image isn't written. |
| Does the driver check a licence or a maximum size? | No sign of it | No licence strings in the driver. Size fields that overflow 32 bits do so at 6 GiB too, and only differences are used. |
| Does the GUI accept 8 GiB? | It should | The GUI refuses images above the licensed maximum. `License.lic` is validly signed with restriction `12GB`. It matches this PC by computer serial only (system volume, MAC and graphics IDs have changed). **Confirm in the GUI before stopping.** |
| What if the licence were not accepted? | Serious | The unlicensed maximum here is 4092 MB. The GUI would refuse to start **even the current 6 GiB disk** after a Stop. |
| Will Windows keep loading the driver? | Yes, for now | See "Windows Driver Policy" below. |

## Defects found and fixed

| # | Defect | Effect | Fix |
|---|---|---|---|
| 1 | The tool crashed at startup when `%TEMP%` was on the missing R: (reproduced) | `-Rollback` unusable exactly when it's needed | Uses a TEMP folder on the system drive |
| 2 | `File.Replace` is two renames, not one atomic step | A power cut in between leaves no image at the path. The driver then creates a blank one. | Hard link, then one atomic rename |
| 3 | Rollback recognised the original by its length | The blank image from #2 has the same length and would be accepted as the original | Uses file identity and the SHA-256 of the backup |
| 4 | Rollback checked the backup's hash only after swapping it in | A damaged backup would replace a good image | Checked first. If it's damaged, nothing changes. |
| 5 | State file written in place | A power cut could leave it empty, and `-Rollback` can't run without it | Atomic, flushed write |
| 6 | Ctrl+C skipped the cleanup | Work file left mounted, or image swapped without the registry change | Ctrl+C is ignored during a resize |
| 7 | `-PostCheck` failed on paths over 260 characters and on any new file | False alarm, leading to an unnecessary rollback | Long paths work. New files are reported, not failed. |
| 8 | Registry change not flushed | A power cut right after "DONE" could lose it (fails safely, no R:) | Flushed |
| 9 | Runbook said a reboot brings the disk back | The GUI's Stop disables the driver and removes the device. Only the GUI's Start brings R: back. | Runbook rewritten |
| 10 | Runbook didn't mention the GUI's overwrite question | Answering "Yes" formats a blank disk over the image | Runbook and tool output say: answer NO |
| 11 | `Migrate-RamDisk.ps1`, trial: if the driver loaded the disk but R: got no letter, the original was put back while the driver was still running | The driver can write to the image path at shutdown and overwrite the restored original | Nothing is put back while the driver is loaded; first a restart with the driver off |
| 12 | A guided `-Rollback` only warned about a loaded driver | Same as #11 | Refused |
| 13 | When the real driver refuses an image, it deletes its `Active` registry key. The rollback needed that key. (Found with the real driver) | `-Undo` stopped halfway after a failed start, exactly when it's needed | The key is optional; the driver makes it again at its next good start |
| 14 | The guided rollback refused if the registry held a size that wasn't from this run | `-Undo` stuck after someone changed the size | Warns and sets the original size |
| 15 | The extra backup copy on the other drive was checked from the disk cache, not flushed. (Found by a power cut in the VM) | After a power cut that copy could be damaged. The original wasn't affected. | Flushed to disk; a damaged or partial copy is noticed and made again |

New: `-ReadyCheck`, to run before stopping the RAMDisk.

## Windows Driver Policy

Since the April 2026 update Windows no longer trusts cross-signed drivers such as this one. This PC is in evaluation mode: every
boot logs event 3076 ("would have been blocked") for `RAMDiskVE.sys`. Each such load resets the countdown to enforcement. Windows
starts blocking after 30 days, 250 hours of use and 3 restarts **without** such a load
([Microsoft](https://support.microsoft.com/en-us/windows/hardware/drivers/the-windows-driver-policy)).
So don't leave the RAMDisk stopped for weeks. This risk exists with or without the resize, and Microsoft can change the policy.

## Guided migration (`Migrate-RamDisk.cmd`)

Avoids the riskiest parts of the manual route:

- **No Stop or Start button.** The driver is turned off for one boot (service start type 4) and then loads the way it does at every boot.
  So the program's licence check and its overwrite question play no part. None of the 139 logged boots found the image "marked dirty",
  which shows that a normal Windows restart leaves it clean. The tool still refuses a dirty image.
- **Only a copy is resized.** The original image is renamed to `.pre-resize.bak`, never rewritten. A second copy, verified by SHA-256, goes to
  another drive before anything else happens.
- **Trial before the restart.** The real driver loads the larger disk once while Windows runs, and every file is checked. During the trial
  the driver stays off for the next boot, so if it crashed Windows, the PC would start normally without R:.
- **Emergency switch.** `C:\RAMDisk-Off.cmd` turns the driver off from Safe Mode or the recovery command prompt.
- **TEMP.** Moved to `%USERPROFILE%\AppData\Local\Temp` in the same restart that removes R:. Moved back only after R: is there and its
  contents are checked. If R: doesn't come back, TEMP stays on `C:` and Windows works normally.
- **Chrome.** Its whole profile is on R: through a junction, and it starts at sign-in. The content check therefore accepts files that were
  written after the resize and still finds a single damaged byte in the others.
- **12 GB.** The driver computes some sizes in 32 bits, but only as differences for the last chunk, which stay correct at 12 GiB.

## Real-driver test (virtual machine)

Windows 11 26H2 (build 26300.9457; this PC has 26300.10253), the real `RAMDiskVE.sys`, the registry settings of this PC and a copy of the 6 GiB
backup image, with real restarts. Separate from this PC; nothing here was changed.

| Step | Result |
|---|---|
| V0 Start with 6 GB, TEMP on R: | passed |
| V1 Driver off: Windows starts normally without R: | passed |
| V2 Resize, trial load by the real driver, restart: 12 GB at boot | passed; 34,832 entries compared, 0 missing, 0 changed |
| V3 Contents checked again after the restart, TEMP back on R:, another restart | passed |
| V4 Tool reports "finished" | passed |
| V5 7 GB of new data written (over 10 GB in use), restart, chkdsk | passed, files byte-identical |
| V6-V8 Undo: original 6 GB image back, starts normally, original contents | passed |

Failures provoked in the same VM. "Undo" means: the original 6 GB image came back and loaded at the next start, with its contents intact.

| | What went wrong | Result |
|---|---|---|
| B1 | Power cut during the resize | Windows starts without R:; the next run starts over and finishes at 12 GB |
| B2 | Power cut while the driver loads the larger disk (trial) | Windows starts without R:; the next run puts the original back |
| B3 | Two power cuts while Windows starts with 12 GB | First run: third start fine. Second run: Windows showed "couldn't be repaired"; one more restart was enough. Migration finished both times. |
| B4 | Resized image cut short | Driver refuses it, Windows starts without R:; undo works |
| B5 | Image header destroyed | Same |
| B6 | Size in the registry doesn't match the image | Same |
| B7 | Image missing at boot | Driver makes a blank image; the tool notices; undo works |
| B8 | File system inside the image destroyed | Windows starts, no R:; undo works |
| B9 | Undo from Safe Mode | Works; Safe Mode doesn't load the driver |
| B10 | `RAMDisk-Off.cmd` at a command prompt outside Windows (boot medium) | Windows then starts without R:; undo works |
| B11 | Driver loads the disk, but it gets another letter than R: | Nothing is put back while the driver runs; after a restart the original comes back unchanged |

In every one of these cases Windows itself started, in B3 once only after an extra restart. A control test with the RAMDisk driver off and the
same two power cuts showed the same repair screen, and one plain restart cleared it too, so it's Windows' reaction to interrupted starts, not the RAMDisk. B1 and B4 first failed and uncovered #15 and #13. B6 and B11 prove #14, #11 and #12. The results are from after the fixes.
V0-V8, B1-B3, B7-B9 and B11 were run with exactly the versions listed below; B4-B6 and B10 with a version that differed only in ignoring spaces
around typed answers.

## What remains

- The VM has other hardware than this PC. The driver only uses memory and the image file, so a difference is unlikely, but not excluded.
- Undo returns R: to its state from before the resize. Anything saved on R: after that is lost.
- The Windows Driver Policy risk (above) exists at any size.

## Test status

**2026-12-27: full suite, elevated, 57 of 57 passed (779 s)** on copies of the 6 GiB backup, with these versions:

- `Resize-RamDiskImage.ps1`: SHA-256 `d19039cac37db89a...`
- `Migrate-RamDisk.ps1`: SHA-256 `1ba78348a09c9c14...`
- `Migrate-RamDisk.cmd`: SHA-256 `c8d2c4d1071788fb...`
- `RAMDisk-Off.cmd`: SHA-256 `8466b0703c7ea50d...` (tested in the VM only)
- `Test-ResizeTool.ps1`: SHA-256 `91c35b0898c2c0e6...`

It covers: refusals, a failure after each of 12 phases, the process killed at 8 points followed by `-Rollback`, 6 -> 8 GiB with an
independent chkdsk and content check, a damaged backup, the guided migration 6 -> 12 GiB and back to 6, a power cut between
the image swap and the registry change (with a damaged backup copy), a disk that never comes back, and the registry state the real driver
leaves behind when it refuses an image. The ready check for 12 GB also passed on the live setup.
Details: `test-results.json`. `TEST-RESULTS.md` describes the older version.
