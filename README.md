# Win10ARMonHVF

**Windows 10 ARM64 on Apple Hypervisor Framework**

Windows 10 ARM64 (builds 19041–19045) crashes during Setup on Macs with Apple Silicon, with the error `SYSTEM_THREAD_EXCEPTION_NOT_HANDLED`. This happens in any VM app that uses Apple's Hypervisor Framework, such as UTM, QEMU, Parallels or VMware Fusion.

The cause is one instruction in the Windows kernel that Apple Silicon won't run. This script makes a copy of your Windows 10 ARM64 ISO with that instruction replaced by an equivalent one.

Older builds (16176 to 18363, including the 1709, 1803, 1809 and 1909 releases, and Windows Server 2016 preview builds 14324 and 14901) have the same instruction. Builds up to 1809 also hang at the boot logo; for those the script also fixes `hal.dll` and `pci.sys`. Build 10586 (version 1511) needs fixes to `pci.sys` and `winload.efi` instead of the kernel, and build 9834 (the earliest ARM64 Windows PE) needs `hal.dll`, `pci.sys` and `winload.efi` fixes. The script checks each file and patches only what that build needs.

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

If you have only an install image (`.wim` or `.esd`), give that instead. The script then patches the image and saves it as `<name>-HVF-patched.wim`, without building an ISO:

```bash
./patch-win10-arm64-hvf.sh install.wim install-patched.wim
```

## Installing Windows

1. Boot the VM from the patched ISO and press any key when asked.
2. A **Startup Settings** menu appears. Press **7** (Disable driver signature enforcement).
3. Install Windows as usual. Press **7** again each time the menu appears, including every later boot.

The menu is needed because the patched files no longer carry Microsoft's signature.

## UTM settings

Builds 16299 and later need no special settings: in UTM choose **Virtualize** → **Windows**, select the patched ISO as the boot ISO, and keep the defaults.

The oldest builds need a few changes. Make them in the VM's settings (select the VM, then click the settings button at the top right) before the first boot. Tested with UTM 5.0.9: 10586 and 14901 boot to the sign-in screen with these settings. The 14324 column follows the QEMU settings that installed it, but wasn't tried in UTM.

| Setting in UTM | 10586 | 14324 | 14901 |
| --- | --- | --- | --- |
| **QEMU** → **QEMU Machine Properties** | `highmem=off,gic-version=2,kernel-irqchip=off` | leave empty | `highmem=off` |
| **QEMU** → **Arguments** (add each line with **New…**) | `-rtc` and `base=2016-01-24,clock=vm` | `-rtc` and `base=2016-04-20,clock=vm` | `-rtc` and `base=2016-09-01,clock=vm` |
| **QEMU** → **Use local time for base clock** | off | off | off |
| **System** → memory | 2048 MiB | 2048 MiB or more | 2048 MiB |
| **Display** → **Emulated Display Card** | `virtio-ramfb` | `virtio-ramfb` | `virtio-ramfb` |
| Disk (**Drives**) → **Interface** | **VirtIO** | **VirtIO** | **VirtIO** |

Notes:
- **QEMU Machine Properties** is added to QEMU's `-machine` option. `highmem=off` keeps all devices below 4 GB, so the VM can't have more than about 3 GB of memory. `gic-version=2,kernel-irqchip=off` gives 10586 the older interrupt controller its HAL needs, emulated by QEMU instead of by macOS.
- The **Arguments** entries set the VM's clock to a date before each build expires. The **Command Line** box below them shows the full QEMU command, so you can check that `-rtc` is there. Leave **Use local time for base clock** off so UTM doesn't add its own clock setting.
- Use `virtio-ramfb` for the display. With plain `ramfb`, UTM's window stays on "Guest has not initialized the display (yet)".
- The disk must use the **VirtIO** interface. Setup in these builds has no working NVMe or AHCI driver, so load the `viostor\w10\ARM64` driver with **Load driver** (see [Older builds](#older-builds)).
- UTM adds both a USB tablet and a USB mouse. On 14324, clicks from the tablet don't register; click **Capture Input** in the VM window's toolbar so the mouse is used instead (press Control+Option to release it).
- Build 16176 also needs **Input** → **USB Support** set to **USB 2.0** instead of **USB 3.0 (XHCI)**.

## Supported builds

Builds 19041 to 19570 are supported, plus these tested older builds: 16299 (1709), 17134 (1803), 17763 (1809), 18362/18363 (1903/1909), Insider builds 16176, 16296, 17133, 17760, 18267 and 18348, Windows Server 2016 builds 14324 and 14901, build 10586 (1511), and Windows PE build 9834. For any other build the script warns you that it's unsupported and untested, and asks whether to continue. Build 19577 and later don't need this patch.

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
| 14901 (Server, rs_onecore) | patched | patched | patched | installs and reaches the desktop (see below) |
| 14324 (Server 2016 TP5) | patched | patched | patched | installs and reaches the desktop (see below) |
| 10586 (1511) | not needed | not needed | patched | reaches the desktop; also needs `winload.efi` patched (see below) |
| 9834 (Windows PE) | not needed | patched | patched | boots to the Windows PE command prompt; also needs `winload.efi` patched (see below) |

- **Interrupt controller (`hal.dll`):** before build 18348 (1903), the HAL expects firmware setup that VMs don't do. The patch lets it accept the VM's interrupt controller (GICv3) and route interrupts itself. The HALs of 10586 and 9834 support only GICv2 and need none of this; 9834's needs a different fix (see below).
- **PCI driver (`pci.sys`):** before build 18348, it uses an instruction pattern that Apple's hypervisor can't handle. The patch replaces it.
- **Build 16176:** Setup has no USB 3 driver, so set the VM's USB controller to USB 2.0. Keyboard and mouse still don't work in Setup on QEMU/UTM, even without the patch, so installing isn't tested.
- **Build 14324 (Windows Server 2016 Technical Preview 5):** installs and reaches the desktop. It needs a few things the other builds don't:
  - **Disk:** Setup has no NVMe driver, and its AHCI (SATA) driver fails to start (Code 31). Use a VirtIO disk and load the VirtIO block driver, `viostor\w10\ARM64` from the [Red Hat VirtIO driver package](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/) (tested with 0.1.302), with **Load driver** on Setup's disk page. In QEMU: `-device virtio-blk-pci,drive=hd`.
  - **Boot menu:** this build uses the older text **Advanced Boot Options** screen, where pressing 7 does nothing. Press **F8** at the Windows Boot Manager if it doesn't appear, use the arrow keys to select **Disable Driver Signature Enforcement**, then press **Enter**. Its position changes: Down 7 times in Setup, 8 times after installing, and 9 when **Repair Your Computer** is also listed.
  - **Clock:** the build expires on 15 July 2016, so set the VM's clock to April 2016 (QEMU: `-rtc base=2016-04-20,clock=vm`).
  - **Mouse:** the absolute USB tablet doesn't click. Use a USB mouse instead (QEMU: `-device usb-mouse` in place of `-device usb-tablet`). The keyboard works on USB 3 (xHCI).
  - **Known issues:** the Start menu doesn't open, so use **Win+R** to run programs. PowerShell can't start (this preview has no .NET).
- **Build 14901 (Windows Server, `rs_onecore_base_sc`):** installs and reaches the desktop with 4 CPUs. Set it up like 14324 (VirtIO disk with `viostor`, USB mouse, the text boot menu with **Disable Driver Signature Enforcement**), plus:
  - **Memory layout:** start QEMU with `-M virt,highmem=off`. With the default layout, Windows can't start the USB controller (Code 12, a resource conflict), so the keyboard, mouse and USB install media don't work.
  - **Clock:** set it to September 2016 (QEMU: `-rtc base=2016-09-01,clock=vm`).
  - **`hal.dll`:** this build leaves the IPI interrupts (SGIs 8–15) enabled where 14324 turns all of them off. The patch handles both and puts every SGI and PPI in Group 1, so the CPUs can signal each other. Without it, Windows hangs at the boot logo whenever the VM has more than one CPU.
  - Setup asks for an Administrator password and finishes normally; it doesn't restart in a loop like 10586.
- **Build 10586 (version 1511, `th2_bnb_arm64`):** reaches the desktop. It was only released as an `install.wim`, so patch that with the script and apply it to a disk yourself. The fixes it needs:
  - **Boot loader (`winload.efi`):** it sets the CPU's system control register (`SCTLR_EL1`) to `0x511d`, which leaves out bits that are fixed at 1 on the CPUs it was written for. Apple Silicon implements them, so a protection that blocks the kernel from touching user memory (PAN) stays on, and Windows hangs at the boot logo. The patch makes it `0x30d0591d`, the value build 14324 uses.
  - **32-bit ARM:** when a 32-bit ARM program starts, this build stops with a blue screen (`PANIC_STACK_SWITCH`), because Apple Silicon can't run 32-bit ARM code. The script renames `Windows\System32\wowarmhw.dll` to `wowarmhw.dll.disabled`, so such programs fail to start instead.
  - **PCI driver (`pci.sys`):** the same fix as 14324. The kernel and `hal.dll` need no change.

  Installing, as in [BetaWiki's guide](https://betawiki.net/wiki/Windows_10_build_10586.1078_(th2_bnb_arm64)):
  1. Boot a Windows PE or Setup disc in the VM with a VirtIO disk and a USB drive holding the patched image and the `viostor\w10\ARM64` driver. The Setup environment of a patched 14324 ISO works (press Shift+F10 for a command prompt).
  2. Load the driver (`drvload viostor.inf`), then use `diskpart` to make a GPT disk with a 100 MB FAT32 EFI partition, a 16 MB MSR partition and an NTFS partition.
  3. `dism /apply-image /imagefile:E:\install-patched.wim /index:1 /applydir:W:\`, then `dism /image:W:\ /add-driver /driver:E:\viostor\viostor.inf`, then `bcdboot W:\Windows /s S: /f UEFI`.
  4. Turn off signature checks for the new boot entry: `bcdedit /store S:\EFI\Microsoft\Boot\BCD /set {default} nointegritychecks on`. Without it, Boot Manager refuses the patched `winload.efi` (error 0xc0000428) before any menu appears, so choosing Disable Driver Signature Enforcement isn't enough.
  5. The Startup Settings menu appears at every boot. Press **Enter** (or **7**) to start Windows.

  QEMU settings that work: `-M virt,highmem=off,gic-version=2 -accel hvf,kernel-irqchip=off -cpu host -m 2048`, a VirtIO disk (`-device virtio-blk-pci`), `-device qemu-xhci -device usb-kbd -device usb-mouse`, and `-rtc base=2016-01-24,clock=vm` (the build expires on 15 July 2016). Its HAL supports only the older GICv2 interrupt controller, and HVF can emulate that only with `kernel-irqchip=off`.

  **Setup restarts after the settings pages:** after the last "Customize settings" page, Windows restarts and goes back to "Hi there". The same happens without HVF, under QEMU's CPU emulation (TCG); the step that creates the user account fails without a network. To get past it, press **Shift+F10** on the "Hi there" page and run:

  ```
  net user User <password> /add /y
  net localgroup Administrators User /add
  reg add HKLM\SYSTEM\Setup /v OOBEInProgress /t REG_DWORD /d 0 /f
  reg add HKLM\SYSTEM\Setup /v SetupType /t REG_DWORD /d 0 /f
  reg add HKLM\SYSTEM\Setup /v SystemSetupInProgress /t REG_DWORD /d 0 /f
  reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State /v ImageState /t REG_SZ /d IMAGE_STATE_COMPLETE /f
  shutdown /r /t 0
  ```

  Then sign in as **User**. An extra `defaultuser0` account is left on the sign-in screen.

  **Known issues:** the Start menu doesn't open, so use **Win+R** to run programs. 32-bit ARM programs don't run. The recovery environment's launcher is broken in this build; BetaWiki's guide shows how to point it at the Command Prompt instead.
- **Build 9834 (`fbl_partner_eeap`, Windows PE only):** the earliest ARM64 Windows PE build, from September 2014. Only a Windows PE image (`winpe.wim`) exists, and it boots to its command prompt with 4 CPUs. Patch it with the script (`./patch-win10-arm64-hvf.sh winpe.wim winpe-patched.wim`). The fixes it needs:
  - **Boot loader (`winload.efi`):** the same problem as 10586. It sets `SCTLR_EL1` to `0x519d`; the patch makes it `0x30d0591d`.
  - **`hal.dll`:** the HAL asks the firmware which PSCI version it implements and knows only 0.1 and 0.2. QEMU reports 1.1, so the HAL falls back to PSCI 0.1, has no way to start CPUs, and stops with `HAL_INITIALIZATION_FAILED` (0x5C). PSCI 1.x uses the same function numbers as 0.2, so the patch makes the HAL use them for any version from 0.2 up.
  - **PCI driver (`pci.sys`):** the same problem as later builds, in five loops of another shape. The kernel needs no change.

  The image has no installer, so it boots as a RAM disk. To make a boot disk on the Mac:
  1. Make a 400 MB FAT32 disk image and open it: `hdiutil create -size 400m -fs "MS-DOS FAT32" -layout MBRSPUD -volname PE9834 pe.dmg`, then `hdiutil attach pe.dmg`.
  2. Copy onto it:
     - `EFI/BOOT/BOOTAA64.EFI`: Boot Manager from the image, `Windows\Boot\EFI\bootmgfw.efi` (`wimlib-imagex extract winpe-patched.wim 1 /Windows/Boot/EFI/bootmgfw.efi`).
     - `EFI/Microsoft/Boot/BCD` and `boot/boot.sdi`: from a Windows 10 ARM64 ISO patched by this script (any build; the patched BCD already shows the boot menu).
     - `sources/boot.wim`: the patched `winpe-patched.wim`.
  3. Turn off signature checks for the boot entry, or Boot Manager refuses the patched `winload.efi` (0xc0000428): `python3 tools/bcd_loadoptions.py --bool /Volumes/PE9834/EFI/Microsoft/Boot/BCD {7619dcc9-fafe-11d9-b411-000476eba25f} 16000048` (that's `nointegritychecks` on the ISO's Windows Setup entry).
  4. Run `hdiutil detach /Volumes/PE9834`, then `hdiutil convert pe.dmg -format UDTO -o pe` and rename `pe.cdr` to `pe.img` (a raw disk image).
  5. Boot it. At the text **Advanced Boot Options** menu, press Down 7 times to **Disable Driver Signature Enforcement** and press **Enter**. A normal start fails because the patched `hal.dll` isn't signed.

  QEMU settings that work: `-M virt,gic-version=2,highmem=off -accel hvf,kernel-irqchip=off -cpu host -smp 4 -m 2048`, the image as a VirtIO disk (`-drive if=none,id=pe,format=raw,file=pe.img -device virtio-blk-pci,drive=pe`), `-device qemu-xhci -device usb-kbd -device usb-tablet`, and `-rtc base=2014-09-10,clock=vm`. Its HAL supports only GICv2, as in 10586. The clock was set to September 2014 in testing; whether the build needs it wasn't checked. It wasn't tried in UTM.
- Only 16299, 14324, 14901 and 10586 have been installed all the way to the desktop. 9834 has no installer; it was booted to its command prompt. The others were tested by booting to Setup and using the keyboard there.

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
python3 tools/patch_winload.py winload.efi winload-patched.efi
```

| Tool | File | Builds that need it |
|---|---|---|
| `patch_nt.py` | `Windows\System32\ntoskrnl.exe` | all supported builds |
| `patch_hal.py` | `Windows\System32\hal.dll` | 9834, 14324 to 18267 |
| `patch_pci.py` | `Windows\System32\drivers\pci.sys` | 9834, 10586 to 18267 |
| `patch_winload.py` | `Windows\System32\winload.efi` | 9834, 10586 |

Exit codes: 0 patched, 3 already patched (the file is copied unchanged), 4 not needed, 5 unrecognized file (nothing is written). Tested on the original files from builds 9834, 10586, 14324, 14901, 16176, 16296, 16299, 17133, 17134, 17760, 17763, 18267, 18348, 18363 and 19044. The patched files aren't signed by Microsoft, so Windows still needs driver signature enforcement disabled (**7** at Startup Settings).

## Notes

- A Windows update that replaces the kernel brings the crash back.
- The other files in `tools` are helpers used while developing the fix: `isoinplace.py` replaces files inside an ISO, `bcd_loadoptions.py` and `regf.py` read and edit BCD files. The script doesn't need them.
