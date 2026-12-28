# ramdisk_resize
A tool for resizing a AMD/Dataram ramdisk

Enlarges the RAMDisk (up to 12 GB) and keeps its contents, with TEMP and restarts handled:

- `Migrate-RamDisk.cmd`: start this. It guides you through three restarts. Options: `-Undo`, `-Status`, `-CleanUp`.
- `RAMDisk-Off.cmd`: emergency switch if Windows does not start. It turns the RAMDisk driver off from Safe Mode or the recovery prompt.
- `REVIEW-GUIDE.md`, section 5: the steps in detail, and what to do if something goes wrong.
- `Resize-RamDiskImage.ps1`: the resize engine. `Test-ResizeTool.ps1`: its tests, which work on copies only.
