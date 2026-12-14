{ pkgs ? import <nixpkgs> {}
, lib ? pkgs.lib
, toolchain
, xml ? toolchain.utils.xml
, fixedsFile ? ./fixeds.json
, fixeds ? lib.importJSON fixedsFile
, dryRunFixeds ? false
}:

rec {
  catalogVersions = "26-15-14-13-12-10.16-10.15-10.14-10.13-10.12-10.11-10.10-10.9-mountainlion-lion-snowleopard-leopard";

  catalogPlist = fetchPlist "https://swscan.apple.com/content/catalogs/others/index-${catalogVersions}.merged-1.sucatalog";
  catalog = lib.importJSON catalogPlist;

  products = catalog.Products;

  allOSInstallers = lib.pipe products [
    # filter only installers
    (lib.filterAttrs (key: product:
      (product.ExtendedMetaInfo or {}) ? InstallAssistantPackageIdentifiers
    ))
    # process
    (lib.mapAttrsToList (key: product: let
      distributionXml = fetchFixed {
        url = product.Distributions.English;
      };
      distributionJson = pkgs.runCommand "${key}.json" {} ''
        ${pkgs.yq}/bin/xq < ${distributionXml} > $out
      '';
      info = lib.pipe distributionJson [
        lib.importJSON
        (xml.getTag "installer-gui-script")
        (root: let
          auxinfo = xml.getTag "auxinfo" root;
          dict = xml.getTag "dict" auxinfo;
          keys = xml.getTags "key" dict;
          values = xml.getTags "string" dict;
          list = lib.zipListsWith lib.nameValuePair keys values;
        in lib.listToAttrs list // {
          title = xml.getTag "title" root;
        })
      ];
    in {
      inherit key distributionJson;
      version = info.VERSION;
      inherit (info) title;
      date = product.PostDate;
    }))
  ];

  osInstallersByVersion = lib.pipe allOSInstallers [
    # group by version
    (lib.groupBy (p: p.version))
    # sort each by date, pick last
    (lib.mapAttrs (v: ps: lib.pipe ps [
      (lib.sort (a: b: a.date < b.date))
      lib.last
      (p: products."${p.key}")
    ]))
  ];

  allCLToolsInstallers = lib.pipe products [
    (lib.filterAttrs (key: product:
      (lib.strings.match ".+CLTools.+" (product.ServerMetadataURL or "") != null)
      || (lib.any (pkg: lib.hasInfix "CLTools" (pkg.URL or "")) (product.Packages or [])
          && (product.Distributions or {}) ? English)
    ))
    (lib.mapAttrsToList (key: product:
      if product ? ServerMetadataURL then let
        metadataPlist = fetchPlist product.ServerMetadataURL;
        metadata = lib.importJSON metadataPlist;
        title = metadata.localization.English.title;
        version = metadata."CFBundleShortVersionString";
      in {
        inherit key title version metadataPlist;
      } else let
        distributionXml = fetchFixed {
          url = product.Distributions.English;
        };
        content = builtins.readFile distributionXml;
        titleMatch = builtins.match ''.*"SU_TITLE"[[:space:]]*=[[:space:]]*"([^"]+)".*'' content;
        versMatch = builtins.match ''.*"SU_VERS"[[:space:]]*=[[:space:]]*"([^"]+)".*'' content;
        title = assert titleMatch != null; lib.head titleMatch;
        version = assert versMatch != null; lib.head versMatch;
      in {
        inherit key title version;
        metadataPlist = distributionXml;
      }
    ))
  ];

  clToolsInstallersByVersion = lib.pipe allCLToolsInstallers [
    # group by version
    (lib.groupBy (p: p.version))
    # filter out betas
    (lib.mapAttrs (_version: installers: lib.filter (installer: lib.strings.match ".*beta.*" installer.title == null) installers))
    # filter out versions with no installers
    (lib.filterAttrs (_version: installers: lib.length installers > 0))
    # check single package
    (lib.mapAttrs (version: installers: assert lib.length installers == 1; products."${(lib.head installers).key}"))
  ];

  # symlink installer packages into dir
  installerScript = installer: lib.pipe (installer.Packages ++ [{
    URL = installer.Distributions.English;
  }]) [
    (map (pkg: lib.optional (pkg ? URL) pkg.URL))
    lib.concatLists
    (map (url: let
      fixed = fetchFixed {
        inherit url;
        skipOnDryRun = true;
      };
    in ''
      ln -s ${fixed} ${lib.escapeShellArg (nameOfFixed fixed)}
    ''))
    (lib.sort (a: b: a < b))
    lib.concatStrings
  ];

  openCoreImage = let
    generateConfigPy = pkgs.writeText "generate_opencore_config.py" ''
      import plistlib, sys

      with open(sys.argv[1], 'rb') as f:
          cfg = plistlib.load(f)

      # Remove sample warning keys
      for k in [k for k in cfg if k.startswith('#')]:
          del cfg[k]

      # Use compiled SSDT-EC.aml (USBX + EC under \_SB.PCI0 for QEMU q35)
      cfg['ACPI']['Add'] = [{
          'Comment': 'SSDT-EC.aml',
          'Enabled': True,
          'Path': 'SSDT-EC.aml',
      }]
      cfg['ACPI']['Delete'] = []
      cfg['ACPI']['Patch'] = []
      # Ensure reliable reboot/shutdown on QEMU q35 without hanging at MACH Reboot
      cfg['ACPI']['Quirks']['FadtEnableReset'] = True

      cfg['Booter']['MmioWhitelist'] = []
      cfg['Booter']['Patch'] = []
      # Booter quirks required by modern nixpkgs OVMF (EDK2 MATs/W^X)
      bq = cfg['Booter']['Quirks']
      bq['AvoidRuntimeDefrag'] = True
      bq['EnableWriteUnprotector'] = False
      bq['ProvideCustomSlide'] = True
      bq['RebuildAppleMemoryMap'] = True
      bq['SetupVirtualMap'] = True
      bq['SyncRuntimePermissions'] = True

      cfg['DeviceProperties']['Add'] = {}
      cfg['DeviceProperties']['Delete'] = {}

      # No third-party kexts required (QEMU isa-applesmc provides SMC natively)
      cfg['Kernel']['Add'] = []
      cfg['Kernel']['Block'] = []
      cfg['Kernel']['Force'] = []
      cfg['Kernel']['Patch'] = []
      cfg['Kernel']['Emulate']['DummyPowerManagement'] = True
      cfg['Kernel']['Quirks']['ForceSecureBootScheme'] = True
      cfg['Kernel']['Quirks']['ProvideCurrentCpuInfo'] = True

      # Auto-boot default OS/Recovery entry quickly via builtin text picker
      cfg['Misc']['Boot']['PickerMode'] = 'Builtin'
      cfg['Misc']['Boot']['PollAppleHotKeys'] = True
      cfg['Misc']['Boot']['Timeout'] = 2
      cfg['Misc']['Debug']['Target'] = 0
      cfg['Misc']['Entries'] = []
      cfg['Misc']['Tools'] = []
      # Scan APFS and HFS+ volumes only (exclude FAT32 ESP to prevent OpenCore boot-loop)
      cfg['Misc']['Security']['AllowSetDefault'] = True
      cfg['Misc']['Security']['ScanPolicy'] = 0x301
      cfg['Misc']['Security']['SecureBootModel'] = 'Disabled'
      cfg['Misc']['Security']['Vault'] = 'Optional'

      # Disable TLB flush timeout panics under KVM host scheduling load
      nvram_apple = cfg['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82']
      nvram_apple['boot-args'] = 'keepsyms=1 tlbto_us=0 serial=3'
      nvram_apple['prev-lang:kbd'] = b'en-US:0'

      # iMac20,1 is natively supported by macOS Tahoe (iMac19,1 was dropped)
      cfg['PlatformInfo']['Generic']['SystemProductName'] = 'iMac20,1'

      cfg['UEFI']['APFS']['MinDate'] = -1
      cfg['UEFI']['APFS']['MinVersion'] = -1
      drv_template = next(d for d in cfg['UEFI']['Drivers'] if d.get('Path') == 'OpenRuntime.efi')
      cfg['UEFI']['Drivers'] = [
          {**drv_template, 'Comment': drv, 'Enabled': True, 'LoadEarly': False, 'Path': drv}
          for drv in ('OpenHfsPlus.efi', 'OpenRuntime.efi')
      ]
      cfg['UEFI']['Output']['Resolution'] = ""
      cfg['UEFI']['ReservedMemory'] = []

      with open(sys.argv[2], 'wb') as f:
          plistlib.dump(cfg, f)
    '';
  in pkgs.runCommand "OpenCore.qcow2" {} ''
    ${pkgs.python3}/bin/python3 ${generateConfigPy} ${opencore}/share/opencore/Sample.plist config.plist
    ${opencore}/bin/ocvalidate config.plist

    # Build a 40 MiB GPT disk with a 38 MiB FAT32 EFI System Partition (>65525 clusters for valid FAT32)
    truncate -s 40M oc.raw
    ${pkgs.parted}/bin/parted -s oc.raw mklabel gpt mkpart EFI fat32 1MiB 39MiB set 1 esp on
    OFFSET=$((2048 * 512))
    SIZE_KB=$((38 * 1024))
    ${pkgs.dosfstools}/bin/mkfs.vfat -F 32 -n EFI -S 512 --offset 2048 oc.raw "$SIZE_KB"
    ${pkgs.mtools}/bin/mmd -i oc.raw@@$OFFSET ::/EFI ::/EFI/BOOT ::/EFI/OC ::/EFI/OC/ACPI ::/EFI/OC/Drivers
    ${pkgs.mtools}/bin/mcopy -i oc.raw@@$OFFSET ${opencore}/share/opencore/EFI/BOOT/BOOTx64.efi ::/EFI/BOOT/BOOTx64.efi
    ${pkgs.mtools}/bin/mcopy -i oc.raw@@$OFFSET ${opencore}/share/opencore/EFI/OC/OpenCore.efi ::/EFI/OC/OpenCore.efi
    ${pkgs.mtools}/bin/mcopy -i oc.raw@@$OFFSET config.plist ::/EFI/OC/config.plist
    ${pkgs.mtools}/bin/mcopy -i oc.raw@@$OFFSET ${opencore}/share/opencore/EFI/OC/ACPI/SSDT-EC.aml ::/EFI/OC/ACPI/SSDT-EC.aml
    ${pkgs.mtools}/bin/mcopy -i oc.raw@@$OFFSET ${opencore}/share/opencore/EFI/OC/Drivers/OpenRuntime.efi ::/EFI/OC/Drivers/OpenRuntime.efi
    ${pkgs.mtools}/bin/mcopy -i oc.raw@@$OFFSET ${opencore}/share/opencore/EFI/OC/Drivers/OpenHfsPlus.efi ::/EFI/OC/Drivers/OpenHfsPlus.efi
    ${qemu}/bin/qemu-img convert -f raw -O qcow2 oc.raw $out
  '';

  macosPackages = { version, baseSystemVersion ? null }: let
    findSinglePackage = installer: name: with lib;
      (findSingle (p: last (splitString "/" p.URL) == name) null null installer.Packages).URL;
    baseSystemImage = if baseSystemVersion != null then
      fetchFixed {
        url = findSinglePackage osInstallersByVersion."${baseSystemVersion}" "BaseSystem.dmg";
        skipOnDryRun = true;
      }
    else let
      installAssistantPkg = fetchFixed {
        url = findSinglePackage osInstallersByVersion."${version}" "InstallAssistant.pkg";
        skipOnDryRun = true;
      };
    in runCommandOrSkipOnDryRun "BaseSystem_${version}.dmg" {} ''
      ${pkgs.python3}/bin/python3 ${./extract_basesystem.py} ${installAssistantPkg} $out
    '';

    iso = runCommandOrSkipOnDryRun "fullInstaller.iso" {} ''
      mkdir -p iso/installer.pkg
      pushd iso/installer.pkg
      ${installerScript osInstallersByVersion."${version}"}
      popd
      ln -s ${initScript} iso/init.sh
      ln -s ${postinstallPackage} iso/bootstrap.pkg
      ${pkgs.cdrtools}/bin/mkisofs -quiet -iso-level 3 -udf -follow-links -o $out iso
    '';

    runVMScript =
    { name ? "macos"
    , hdd
    , vars
    , iso ? null
    , qmpSocket ? null
    , opts ? []
    }: pkgs.writeShellScript "run.sh" (''
      ${qemu}/bin/qemu-system-x86_64 ${lib.concatStringsSep " " ([
        "-name ${name}"
        "-enable-kvm"
        "-pidfile vm.pid"
        "-smp 4,cores=4,threads=1,sockets=1"
        "-m 8G"
        "-cpu Skylake-Client,-hle,-rtm,kvm=on,vendor=GenuineIntel,+invtsc,vmware-cpuid-freq=on,+pcid,+ssse3,+sse4.2,+popcnt,+avx,+aes,+xsave,+xsaveopt,check"
        "-machine type=q35,accel=kvm"

        # magic string
        "-device isa-applesmc,osk='ourhardworkbythesewordsguardedpleasedontsteal(c)AppleComputerInc'"

        "-smbios type=2"
        "-device vmware-svga"
        "-rtc base=utc,clock=vm"
        "-device qemu-xhci,id=xhci"
        "-device usb-kbd,bus=xhci.0 -device usb-tablet,bus=xhci.0"
        "-device usb-ehci,id=ehci"
        "-global ICH9-LPC.acpi-pci-hotplug-with-bridge-support=off"
        "-device ich9-ahci,id=sata"
        "-drive if=pflash,format=raw,readonly=on,file=${pkgs.OVMF.fd}/FV/OVMF_CODE.fd"
        "-drive if=pflash,format=qcow2,file=${vars}"
        "-drive id=OpenCoreBoot,if=none,snapshot=on,format=qcow2,file=${openCoreImage}"
        "-device ide-hd,bus=sata.0,drive=OpenCoreBoot,model=OpenCoreBoot"
        "-drive id=MacHDD,if=none,file=${hdd},format=qcow2,cache=unsafe,discard=unmap,detect-zeroes=unmap"
        "-device ide-hd,bus=sata.1,drive=MacHDD,model=MacHDD"
        "-netdev user,id=net0,hostfwd=tcp:127.0.0.1:${vmSshPort}-:22"
        "-device virtio-net-pci,netdev=net0,id=net0"
        "-serial file:serial.log"
      ]
      ++ lib.optional (qmpSocket != null) "-qmp unix:${qmpSocket},server,nowait"
      ++ lib.optionals (iso != null) [
        "-drive id=CDROM,if=none,file=${iso},snapshot=on"
        "-device ide-hd,bus=sata.4,drive=CDROM,model=CDROM"
      ]
      ++ opts
      ++ [
        "-vnc unix:vnc.socket"
      ])} &
      while [[ ! -f vm.pid ${lib.optionalString (qmpSocket != null) ''|| ! -S ${qmpSocket} ''}]]
      do
        sleep 1
      done
    '');

    runInstall = { hdd, vars }: pkgs.writeShellScript "runInstall.sh" ''
      set -eu
      ${runVMScript {
        inherit hdd vars iso;
        qmpSocket = "vm.socket";
        opts = [
          "-drive id=InstallHDD,if=none,file=installhdd.qcow2,format=qcow2,cache=unsafe,discard=unmap,detect-zeroes=unmap"
          "-device ide-hd,bus=sata.2,drive=InstallHDD,model=InstallHDD"
          "-drive id=InstallMediaBase,if=none,format=dmg,snapshot=on,file=${baseSystemImage}"
          "-device ide-hd,bus=sata.3,drive=InstallMediaBase,model=InstallMediaBase"
        ];
      }}

      PATH=$PATH:${pkgs.tesseract4}/bin SOCKET_PATH=vm.socket ${pkgs.nodejs}/bin/node ${./init.js}
    '';

    initScript = pkgs.writeScript "initScript.sh" ''
      #!/bin/bash
      exec >/dev/console 2>&1
      set -euo pipefail

      # format physical drives (collect before formatting so synthesized APFS containers are skipped)
      PHYSICAL_DISKS=$(diskutil list physical | awk '/^\/dev\/disk/ {print $1}')
      processDisk () {
        diskutil info -plist "$1" > /tmp/sizeinfo 2>/dev/null || return 0
        MediaName="$(/usr/libexec/PlistBuddy -c 'Print :MediaName' /tmp/sizeinfo 2>/dev/null || true)"
        if [ "$MediaName" = 'MacHDD' ]
        then
          echo "Formatting MacHDD ($1)..."
          diskutil eraseDisk APFSX MacHDD GPT "$1"
        fi
        if [ "$MediaName" = 'InstallHDD' ]
        then
          echo "Formatting InstallHDD ($1)..."
          diskutil eraseDisk APFSX InstallHDD GPT "$1"
        fi
      }
      for d in $PHYSICAL_DISKS; do
        processDisk "$d"
      done

      # work around bug in installer postinstall scripts
      ln -s /Volumes/InstallHDD/Applications /Volumes/InstallHDDApplications
      # unpack installer (modern .dist volumeCheck rejects empty volumes, so install InstallAssistant.pkg directly when present)
      if [ -f /Volumes/CDROM/installer.pkg/InstallAssistant.pkg ]; then
        installer -pkg /Volumes/CDROM/installer.pkg/InstallAssistant.pkg -target /Volumes/InstallHDD
      else
        installer -pkg /Volumes/CDROM/installer.pkg/*.dist -target /Volumes/InstallHDD
      fi
      # run installer
      /Volumes/InstallHDD/Applications/Install\ macOS\ *.app/Contents/Resources/startosinstall \
        --agreetolicense --nointeraction --forcequitapps \
        --volume /Volumes/MacHDD \
        --installpackage /Volumes/CDROM/bootstrap.pkg
    '';

    postinstallPackage = let
      postinstallScript = pkgs.writeScript "postinstall.sh" ''
        #!/bin/bash
        exec >/dev/console 2>&1
        set -ux

        echo "=== COIL BOOTSTRAP POSTINSTALL STARTED target=$3 ==="

        if [ -f "$3/private/var/db/.CoilBootstrapDone" ]; then
          echo "=== COIL BOOTSTRAP ALREADY DONE, EXITING ==="
          exit 0
        fi

        PlistBuddy=/usr/libexec/PlistBuddy
        target_ds_node="$3/private/var/db/dslocal/nodes/Default"

        # disable welcome screen
        touch "$3/private/var/db/.AppleSetupDone" || true
        touch "$3/var/db/.AppleSetupDone" || true

        # disable power saving stuff
        pmset -a displaysleep 0 disksleep 0 sleep 0 womp 0 || true
        defaults -currentHost write com.apple.screensaver idleTime 0 || true

        # create user
        sysadminctl -addUser ${vmUser} -password ${vmUserPassword} -admin || true
        if ! id ${vmUser} >/dev/null 2>&1; then
          dscl . -create /Users/${vmUser}
          dscl . -create /Users/${vmUser} UserShell /bin/zsh
          dscl . -create /Users/${vmUser} RealName ${vmUser}
          dscl . -create /Users/${vmUser} UniqueID 501
          dscl . -create /Users/${vmUser} PrimaryGroupID 20
          dscl . -create /Users/${vmUser} NFSHomeDirectory /Users/${vmUser}
          dscl . -passwd /Users/${vmUser} ${vmUserPassword}
          dscl . -append /Groups/admin GroupMembership ${vmUser}
          createhomedir -c -u ${vmUser} || mkdir -p /Users/${vmUser}
          chown -R ${vmUser}:staff /Users/${vmUser}
        fi

        # add to sudoers
        cp "$3/etc/sudoers" "$3/etc/sudoers.orig" || true
        echo "${vmUser} ALL=(ALL) NOPASSWD: ALL" >> "$3/etc/sudoers"

        # add user to admin group memberships
        USER_GUID=$($PlistBuddy -c 'Print :generateduid:0' "$target_ds_node/users/${vmUser}.plist" 2>/dev/null || true)
        if [ -n "$USER_GUID" ]; then
          $PlistBuddy -c 'Add :groupmembers: string '"$USER_GUID" "$target_ds_node/groups/admin.plist" || true
        fi

        # add user to SSH SACL group membership
        dseditgroup -o edit -a ${vmUser} -t user com.apple.access_ssh || true
        ssh_group="$target_ds_node/groups/com.apple.access_ssh.plist"
        if [ -f "$ssh_group" ] && [ -n "$USER_GUID" ]; then
          $PlistBuddy -c 'Add :groupmembers array' "$ssh_group" || true
          $PlistBuddy -c 'Add :groupmembers:0 string '"$USER_GUID" "$ssh_group" || true
          $PlistBuddy -c 'Add :users array' "$ssh_group" || true
          $PlistBuddy -c 'Add :users:0 string ${vmUser}' "$ssh_group" || true
        fi

        # enable SSH
        /bin/launchctl enable system/com.openssh.sshd || true
        /bin/launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist || true
        systemsetup -f -setremotelogin on || true

        # authorize key
        mkdir -p "$3/Users/${vmUser}/.ssh"
        echo ${lib.escapeShellArg (builtins.readFile "${vmUserKey}/key.pub")} > "$3/Users/${vmUser}/.ssh/authorized_keys"
        chown -R ${vmUser} "$3/Users/${vmUser}/.ssh" || true
        chmod 700 "$3/Users/${vmUser}/.ssh"
        chmod 600 "$3/Users/${vmUser}/.ssh/authorized_keys"

        touch "$3/private/var/db/.CoilBootstrapDone" || true
        echo "=== COIL BOOTSTRAP POSTINSTALL FINISHED, POWERING OFF ==="
        sync

        # poweroff
        shutdown -h now
      '';
    in pkgs.runCommand "bootstrap.pkg" {} ''
      mkdir -p flat/bootstrap.pkg
      # installable files
      mkdir root
      pushd root
      # no files so far
      find . | ${pkgs.cpio}/bin/cpio -o --format odc --owner 0:80 | gzip -c > ../flat/bootstrap.pkg/Payload
      popd
      # bom file
      ${pkgs.bomutils.overrideAttrs (attrs: {
        # causes runtime crash
        hardeningDisable = ["fortify3"];
      })}/bin/mkbom -u 0 -g 80 root flat/bootstrap.pkg/Bom
      # scripts
      mkdir scripts
      cp ${postinstallScript} scripts/postinstall
      pushd scripts
      find . | ${pkgs.cpio}/bin/cpio -o --format odc --owner 0:80 | gzip -c > ../flat/bootstrap.pkg/Scripts
      popd
      # PackageInfo
      cp ${pkgs.writeText "PackageInfo" ''
        <?xml version="1.0" encoding="utf-8"?>
        <pkg-info overwrite-permissions="true" relocatable="false" identifier="coil.macos.bootstrap" postinstall-action="none" version="1" format-version="2" auth="root">
          <payload numberOfFiles="1" installKBytes="0"/>
          <scripts>
            <postinstall file="./postinstall"/>
          </scripts>
        </pkg-info>
      ''} flat/bootstrap.pkg/PackageInfo
      # Distribution
      cp ${pkgs.writeText "Distribution" ''
        <?xml version="1.0" encoding="utf-8"?>
        <installer-gui-script minSpecVersion="1">
          <pkg-ref id="coil.macos.bootstrap">
            <bundle-version/>
          </pkg-ref>
          <options customize="never" require-scripts="false" hostArchitectures="x86_64,arm64"/>
          <choices-outline>
            <line choice="default">
              <line choice="coil.macos.bootstrap"/>
            </line>
          </choices-outline>
          <choice id="default"/>
          <choice id="coil.macos.bootstrap" visible="false">
            <pkg-ref id="coil.macos.bootstrap"/>
          </choice>
          <pkg-ref id="coil.macos.bootstrap" version="1" onConclusion="none" installKBytes="0">#bootstrap.pkg</pkg-ref>
        </installer-gui-script>
      ''} flat/Distribution
      # package
      cd flat
      ${pkgs.xar}/bin/xar --compression none -cf $out *
    '';

    initialImage = runCommandOrSkipOnDryRun "macos_${version}.qcow2" {} ''
      set -eu
      mkdir $out
      ${qemu}/bin/qemu-img create -qf qcow2 $out/hdd.qcow2 256G
      ${qemu}/bin/qemu-img create -qf qcow2 installhdd.qcow2 128G
      ${qemu}/bin/qemu-img convert -f raw -O qcow2 ${pkgs.OVMF.fd}/FV/OVMF_VARS.fd $out/vars.qcow2
      ${runInstall {
        hdd = "$out/hdd.qcow2";
        vars = "$out/vars.qcow2";
      }}
      VM_PID=$(<vm.pid)
      echo 'Waiting for install to finish...'
      (
        tail -F serial.log 2>/dev/null | ${pkgs.python3}/bin/python3 -u -c '
import sys
buf = b""
for ch in iter(lambda: sys.stdin.buffer.read(1), b""):
    if ch in (b"\x00", b"\r"): continue
    if ch == b"\n":
        line = buf.decode("utf-8", "replace").strip()
        buf = b""
        if any(k in line for k in ("Formatting ", "installer:", "startosinstall", "Validating integrity", "Operation success - OSISUnarchive", "percent ", "COIL BOOTSTRAP", "Darwin Kernel", "panic", "PANIC", "Reboot", "shutdown -h")):
            print(line[:200], flush=True)
    else:
        buf += ch
' || true
      ) &
      LOG_PID=$!
      timeout 3h tail --pid="$VM_PID" -f /dev/null || {
        kill $LOG_PID 2>/dev/null || true
        echo 'Install timed out! Last lines of serial.log:'
        tr -d '\0\r' < serial.log | tail -n 80 || true
        kill "$VM_PID" 2>/dev/null || true
        exit 1
      }
      kill $LOG_PID 2>/dev/null || true
    '';

    step =
    { baseImage ? initialImage
    , name ? "macos_${version}-step"
    , extraMount ? null
    , extraMountIn ? true
    , extraMountOut ? true
    , beforeScript ? ""
    , command
    , afterScript ? ""
    , fastHddOut ? !(extraMount != null && extraMountOut) && afterScript == ""
    , impure ? false
    }: let
      ssh_run = command: ssh_run_raw (lib.escapeShellArg command);
      ssh_run_raw = rawCommand: "${pkgs.openssh}/bin/ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o PubkeyAuthentication=yes -o PasswordAuthentication=no -i ${vmUserKey}/key -p ${vmSshPort} ${vmUser}@127.0.0.1 ${rawCommand}";
      scp_to = src: dst: let
        srcArg = lib.escapeShellArg src;
        dstArg = lib.escapeShellArg dst;
      in ''tar -chf - --mode=u+rw -C "$(dirname "$(readlink -f ${srcArg})")" "$(basename "$(readlink -f ${srcArg})")" | ${ssh_run "tar -xf - --strip-components=1 -C ${dstArg}"}'';
      scp_from = src: dst: let
        srcArg = lib.escapeShellArg src;
        dstArg = lib.escapeShellArg dst;
      in "${ssh_run ''tar -chf - -C "$(dirname ${srcArg})" "$(basename ${srcArg})"''} | tar -xf - --strip-components=1 -C ${dstArg}";
      hdd = if fastHddOut then "$out/hdd.qcow2" else "hdd.qcow2";
      vars = if fastHddOut then "$out/vars.qcow2" else "vars.qcow2";
      mountIn = "/Volumes/MountHDD/in";
      mountOut = "/Volumes/MountHDD/out";
    in runCommandOrSkipOnDryRun name (if impure then { __impure = true; } else {}) ''
      set -eu
      ${lib.optionalString fastHddOut ''
        mkdir $out
      ''}
      OK=""
      for i in {1..3}
      do
        ${qemu}/bin/qemu-img create -qf qcow2 -b ${baseImage}/hdd.qcow2 -F qcow2 ${hdd}
        ${qemu}/bin/qemu-img create -qf qcow2 mounthdd.qcow2 128G
        ${qemu}/bin/qemu-img create -qf qcow2 -b ${baseImage}/vars.qcow2 -F qcow2 ${vars}
        echo 'Starting VM...'
        ${runVMScript {
          inherit hdd vars;
          opts = [
            "-drive id=MountHDD,if=none,file=mounthdd.qcow2,format=qcow2,cache=unsafe,discard=unmap,detect-zeroes=unmap"
            "-device ide-hd,bus=sata.2,drive=MountHDD,model=MountHDD"
          ];
        }}
        VM_PID=$(<vm.pid)
        for j in {1..180}
        do
          if ${ssh_run "true"}
          then
            OK=ok
            echo 'Connected.'
            break 2
          fi
          sleep 1
        done
        echo "Connecting to VM: attempt $i failed. Last lines of serial.log:"
        tr -d '\0\r' < serial.log | tail -n 40 || true
        kill -9 "$VM_PID" 2>/dev/null || true
        tail --pid="$VM_PID" -f /dev/null 2>/dev/null || true
        rm -f ${hdd} ${vars} mounthdd.qcow2 serial.log .ssh/known_hosts
      done
      if [ "$OK" != 'ok' ]
      then
        echo 'Connecting to VM: all attempts failed'
        exit 1
      fi
      ${beforeScript}
      ${lib.optionalString (extraMount != null && (extraMountIn || extraMountOut)) ''
        for i in {1..60}
        do
          MOUNT_HDD=$(${ssh_run "diskutil list -plist"} | ${plist2json}/bin/plist2json | ${pkgs.jq}/bin/jq -r '.AllDisksAndPartitions[] | select(.Content == "").DeviceIdentifier')
          if [ "$MOUNT_HDD" != "" ]
          then
            break
          fi
          echo "Finding mount disk attempt $i failed"
          sleep 1
        done
        if [ "$MOUNT_HDD" == "" ]
        then
          echo 'Failed to find mount disk'
          exit 1
        fi
        ${lib.pipe ''
          diskutil eraseDisk APFSX MountHDD GPT /dev/MOUNT_HDD
          mkdir ${mountIn} ${mountOut}
        '' [
          lib.escapeShellArg
          (lib.replaceStrings ["MOUNT_HDD"] ["'$MOUNT_HDD'"])
          ssh_run_raw
        ]}
      ''}
      ${lib.optionalString (extraMount != null && extraMountIn) ''
        echo 'Copying extra mount data in...'
        ${scp_to extraMount mountIn}
        rm -r ${lib.escapeShellArg extraMount}
      ''}
      ${lib.optionalString (extraMount != null && extraMountOut) ''
        ${ssh_run ''
          mkdir -p ${mountOut}
        ''}
      ''}
      ${ssh_run ''
        set -eu
        echo 'Performing command...'
        ${command {
          inherit mountIn mountOut;
        }}
      ''}
      ${lib.optionalString (extraMount != null && extraMountOut) ''
        echo 'Copying extra mount data out...'
        mkdir ${extraMount}
        ${scp_from mountOut extraMount}
      ''}
      echo 'Shutting down VM...'
      ${ssh_run ''
        sudo shutdown -h now
      ''} || true
      timeout 120s tail --pid="$VM_PID" -f /dev/null
      ${afterScript}
    '';

    clToolsImage = { clToolsVersion ? latestCLToolsVersion }: step {
      name = "macos_${version}_cltools_${clToolsVersion}.qcow2";
      extraMount = "data";
      extraMountOut = false;
      beforeScript = ''
        mkdir data
        pushd data
        ${installerScript clToolsInstallersByVersion."${clToolsVersion}"}
        popd
      '';
      command = { mountIn, ... }: ''
        # On modern macOS, `installer -pkg *.dist` rejects raw distribution XML files,
        # so install component .pkg files directly (Executables first, then SDKs/other pkgs).
        for pkg in ${mountIn}/CLTools_Executables*.pkg; do
          [ -f "$pkg" ] && sudo installer -pkg "$pkg" -target /
        done
        for pkg in ${mountIn}/*.pkg; do
          case "$(basename "$pkg")" in
            CLTools_Executables*.pkg|*DevSDK_Remove*) continue ;;
          esac
          [ -f "$pkg" ] && sudo installer -pkg "$pkg" -target /
        done
      '';
    };

  in {
    inherit initialImage step clToolsImage;
  };

  fetchPlist = url: let
    fixed = fetchFixed {
      inherit url;
    };
  in pkgs.runCommand "${nameOfFixed fixed}.json" {} ''
    ${plist2json}/bin/plist2json < ${fixed} > $out
  '';

  openCoreSrc = pkgs.fetchgit {
    inherit (fixeds.fetchgit."https://github.com/acidanthera/OpenCorePkg.git##latest_release") url rev sha256;
    fetchSubmodules = false;
  };

  audkSrc = pkgs.fetchgit {
    inherit (fixeds.fetchgit."https://github.com/acidanthera/audk.git") url rev sha256;
    fetchSubmodules = false;
  };

  opencore = pkgs.callPackage ./opencore.nix {
    inherit openCoreSrc audkSrc;
    version = fixeds.fetchgit."https://github.com/acidanthera/OpenCorePkg.git##latest_release".tag;
  };

  plist2json = pkgs.callPackage ./plist2json {};

  qemu = pkgs.qemu_kvm;

  # macOS Tahoe
  majorOSVersion = "26";
  latestOSVersion = lib.pipe allOSInstallers [
    (lib.filter (info: lib.hasPrefix "${majorOSVersion}." info.version && builtins.compareVersions info.version majorOSVersion >= 0))
    (lib.sort (a: b: [(builtins.compareVersions a.version b.version) a.date] > [0 b.date]))
    lib.head
    (info: info.version)
  ];
  packages = macosPackages {
    version = latestOSVersion;
  };

  latestCLToolsVersion = lib.pipe clToolsInstallersByVersion [
    (lib.mapAttrsToList (version: _installer: version))
    (lib.sort (a: b: builtins.compareVersions a b > 0))
    lib.head
  ];

  vmUser = "vagrant";
  vmUserPassword = "vagrant";
  # just some random port
  # TODO: actually use random port or use hostfwd unix:
  # (if it ever gets implemented https://gitlab.com/qemu-project/qemu/-/issues/347)
  # in impure mode this port is opened on host's localhost, and so may conflict
  vmSshPort = "43278";

  vmUserKey = pkgs.runCommand "userKey" {} ''
    mkdir $out
    ${pkgs.openssh}/bin/ssh-keygen -t ed25519 -f $out/key -C ${vmUser}
  '';

  allInstallersMetadatas = let
    installers
      =  map (o: "${o.distributionJson}\n") allOSInstallers
      ++ map (o: "${o.metadataPlist}\n") allCLToolsInstallers
      ;
  in lib.pipe installers [
    lib.concatStrings
    (pkgs.writeText "allInstallersMetadatas")
  ];

  metaUnfree = {
    license = lib.licenses.unfree;
  };

  fetchFixed = { url, skipOnDryRun ? false }: if dryRunFixeds
    then let
      fileExt = lib.last (lib.splitString "." url);
      ignoreEtag = {
        dist = true;
        plist = true;
        smd = true;
      }."${fileExt}" or false;
    in builtins.trace "FIXED_FETCHURL: ${builtins.toJSON ({
      inherit url;
      ignore_last_modified = true;
    } // lib.optionalAttrs ignoreEtag {
      ignore_etag = true;
    })}" (if skipOnDryRun then pkgs.writeText "fetchFixed_dryRun" url else builtins.fetchurl url)
    else pkgs.fetchurl {
      inherit (fixeds.fetchurl."${url}") url sha256 name;
      meta = metaUnfree;
    }
  ;
  runCommandOrSkipOnDryRun = if dryRunFixeds
    then name: env: script: pkgs.writeText "runCommandOrSkipOnDryRun_dryRun" script
    else pkgs.runCommand
  ;
  nameOfFixed = fixed: if builtins.typeOf fixed == "string"
    then lib.last (lib.splitString "/" fixed)
    else fixed.name;

  touch = {
    inherit catalogPlist allInstallersMetadatas vmUserKey;
    inherit (packages) initialImage;
    clToolsImage = packages.clToolsImage {};

    autoUpdateScript = pkgs.writeShellScript "autoUpdateScript" ''
      set -euo pipefail

      nix build -L --impure --expr ${lib.escapeShellArg ''
        (import ${./.} {
          toolchain = import ${toolchain.path} {};
          dryRunFixeds = true;
        }).touch
      ''} --no-link 2>&1 \
      | ${pkgs.gnugrep}/bin/grep -F FIXED_FETCHURL \
      | ${pkgs.gnused}/bin/sed -Ee 's/^.*FIXED_FETCHURL: (.+)$/\1/' \
      | ${pkgs.jq}/bin/jq -sS --slurpfile fixeds ${fixedsFile} ${lib.escapeShellArg ''
        $fixeds[0].fetchurl as $fetchurl_old |
        $fixeds[0] + {
          fetchurl: map({
            key: .url,
            value: (if $fetchurl_old[.url]
              then $fetchurl_old[.url] + .
              else .
            end)
          }) | from_entries
        }
      ''} > fixeds1.json

      ${toolchain.autoUpdateFixedsScript "./fixeds1.json"}

      rm fixeds1.json
    '';
  };
}
