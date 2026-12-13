# Win10ARMonHVF

**Windows 10 ARM64 on Apple Hypervisor Framework**

Windows 10 ARM64 (builds 19041–19045) crashes during Setup on Macs with Apple Silicon, with the error `SYSTEM_THREAD_EXCEPTION_NOT_HANDLED`. This happens in any VM app that uses Apple's Hypervisor Framework, such as UTM, QEMU, Parallels or VMware Fusion.

The cause is one instruction in the Windows kernel that Apple Silicon won't run. This script makes a copy of your Windows 10 ARM64 ISO with that instruction replaced by an equivalent one.

Older builds (16176 to 18363, including the 1709, 1803, 1809 and 1909 releases, and Windows Server 2016 Technical Preview 5 build 14324) have the same instruction. Builds up to 1809 also hang at the boot logo; for those the script also fixes `hal.dll` and `pci.sys`. It checks each file and patches only what that build needs.

![Windows 10 version 1709 (build 16299.461) running in Parallels on an Apple M5 MacBook Air](screenshots/win10-1709-parallels-m5.webp)

*Windows 10 version 1709 (build 16299.461), installed from a patched ISO, running in Parallels Desktop on an Apple M5 MacBook Air.*

## Requirements

- macOS
- python3
- wimlib (`brew install wimlib`; the script offers to install it)
- About 4.5 times the ISO's size in free disk space

## Usage

```bash
./patch-win10-arm64-hvf.sh
```

Drag your ISO into the Terminal window when asked. The patched ISO is saved next to it as `<name>-HVF-patched.iso`, and your original ISO isn't changed.

You can also pass the paths directly:

```bash
./patch-win10-arm64-hvf.sh input.iso output.iso
```

## Installing Windows

1. Boot the VM from the patched ISO and press any key when asked.
2. A **Startup Settings** menu appears. Press **7** (Disable driver signature enforcement).
3. Install Windows as usual. Press **7** again each time the menu appears, including every later boot.

The menu is needed because the patched files no longer carry Microsoft's signature.

## Supported builds

Builds 19041 to 19570 are supported, plus these tested older builds: 16299 (1709), 17134 (1803), 17763 (1809), 18362/18363 (1903/1909), Insider builds 16176, 16296, 17133, 17760, 18267 and 18348, and Windows Server 2016 build 14324. For any other build the script warns you that it's unsupported and untested, and asks whether to continue. Build 19577 and later don't need this patch.

### Older builds

| Build | Kernel | `hal.dll` | `pci.sys` | Tested |
|---|---|---|---|---|
| 16299 (1709) | patched | patched | patched | installs and reaches the desktop |
| 17134 (1803) | patched | patched | patched | boots to Setup, keyboard works |
| 17763 (1809) | patched | patched | patched | boots to Setup, keyboard works |
| 18363 (1909) | patched | not needed | not needed | boots to Setup, keyboard works |
| 16176 | patched | patched | patched | boots, no input (see below) |
| 16296 | patched | patched | patched | boots, keyboard works |
| 17133 | patched | patched | patched | boots, keyboard works |
| 17760 | patched | patched | patched | boots, keyboard works |
| 18267 | patched | patched | patched | boots, keyboard works |
| 18348 | patched | not needed | not needed | boots, keyboard works |
| 14324 (Server 2016 TP5) | patched | patched | patched | installs and reaches the desktop (see below) |

- **Interrupt controller (`hal.dll`):** before build 18348 (1903), the HAL expects firmware setup that VMs don't do. The patch lets it accept the VM's interrupt controller (GICv3) and route interrupts itself.
- **PCI driver (`pci.sys`):** before build 18348, it uses an instruction pattern that Apple's hypervisor can't handle. The patch replaces it.
- **Build 16176:** Setup has no USB 3 driver, so set the VM's USB controller to USB 2.0. Keyboard and mouse still don't work in Setup on QEMU/UTM, even without the patch, so installing isn't tested.
- **Build 14324 (Windows Server 2016 Technical Preview 5):** installs and reaches the desktop. It needs a few things the other builds don't:
  - **Disk:** Setup has no NVMe driver, and its AHCI (SATA) driver fails to start (Code 31). Use a VirtIO disk and load the VirtIO block driver, `viostor\w10\ARM64` from the [Red Hat VirtIO driver package](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/) (tested with 0.1.302), with **Load driver** on Setup's disk page. In QEMU: `-device virtio-blk-pci,drive=hd`.
  - **Boot menu:** this build uses the older text **Advanced Boot Options** screen, where pressing 7 does nothing. Press **F8** at the Windows Boot Manager if it doesn't appear, use the arrow keys to select **Disable Driver Signature Enforcement**, then press **Enter**. Its position changes: Down 7 times in Setup, 8 times after installing, and 9 when **Repair Your Computer** is also listed.
  - **Clock:** the build expires on 15 July 2016, so set the VM's clock to April 2016 (QEMU: `-rtc base=2016-04-20,clock=vm`).
  - **Mouse:** the absolute USB tablet doesn't click. Use a USB mouse instead (QEMU: `-device usb-mouse` in place of `-device usb-tablet`). The keyboard works on USB 3 (xHCI).
  - **Known issues:** the Start menu doesn't open, so use **Win+R** to run programs. PowerShell can't start (this preview has no .NET).
- Only 16299 and 14324 have been installed all the way to the desktop. The others were tested by booting to Setup and using the keyboard there.

## Built-in apps close as soon as they open

Microsoft Store, Photos, Camera, Mail, Sticky Notes and other built-in apps may close immediately, while Settings and Calculator work. This isn't caused by the patch. Windows 10 ships many of its built-in apps as 32-bit ARM, and Apple Silicon can't run 32-bit ARM code at all. The fix is to replace them with the 64-bit ARM versions from Microsoft.

1. Connect the VM to the internet.
2. Open Command Prompt as administrator and run:

   ```
   powershell -c "Get-CimInstance -Namespace root/cimv2/mdm/dmmap -ClassName MDM_EnterpriseModernAppManagement_AppManagement01 | Invoke-CimMethod -MethodName UpdateScanMethod"
   ```

   This asks Windows to update its Store apps in the background, without opening the Store.
3. Wait about 10 minutes, then run the same command again. The first run updates the Microsoft Store. The second updates most of the other apps.

To see which apps are still 32-bit ARM:

```
powershell -c "Get-AppxPackage | ? {$_.Architecture -eq 'Arm' -and -not $_.IsFramework} | select Name,Version"
```

Tested on build 19045 (22H2). After two runs, Paint, OneNote and some Xbox components were still 32-bit ARM, so those may keep closing.

## Patching single files

The `tools` folder has standalone patchers for each file, for example to fix an installed system or an image you build yourself. Each takes an input file and an output file, and uses the same patch code as the main script:

```
python3 tools/patch_nt.py ntoskrnl.exe ntoskrnl-patched.exe
python3 tools/patch_hal.py hal.dll hal-patched.dll
python3 tools/patch_pci.py pci.sys pci-patched.sys
```

| Tool | File | Builds that need it |
|---|---|---|
| `patch_nt.py` | `Windows\System32\ntoskrnl.exe` | all supported builds |
| `patch_hal.py` | `Windows\System32\hal.dll` | 14324 to 18267 |
| `patch_pci.py` | `Windows\System32\drivers\pci.sys` | 14324 to 18267 |

Exit codes: 0 patched, 3 already patched (the file is copied unchanged), 4 not needed, 5 unrecognized file (nothing is written). Tested on the original files from builds 14324, 16176, 16296, 16299, 17133, 17134, 17760, 17763, 18267, 18348, 18363 and 19044. The patched files aren't signed by Microsoft, so Windows still needs driver signature enforcement disabled (**7** at Startup Settings).

## Notes

- A Windows update that replaces the kernel brings the crash back.
- The other files in `tools` are helpers used while developing the fix: `isoinplace.py` replaces files inside an ISO, `bcd_loadoptions.py` and `regf.py` read and edit BCD files. The script doesn't need them.
