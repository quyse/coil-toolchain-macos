{ stdenv
, lib
, python3
, nasm
, bc
, acpica-tools
, libuuid
, brotli
, openssl_3_5
, openCoreSrc
, audkSrc
, version ? "1.0.8"
}:

stdenv.mkDerivation {
  pname = "opencore";
  inherit version;
  dontUnpack = true;

  nativeBuildInputs = [
    python3
    nasm
    bc
    acpica-tools
  ];

  buildInputs = [
    libuuid
  ];

  hardeningDisable = [ "all" ];

  env = {
    GCC_BIN = stdenv.cc.targetPrefix;
    GCC_X64_PREFIX = stdenv.cc.targetPrefix;
    PYTHON_COMMAND = lib.getExe python3;
    NIX_CFLAGS_COMPILE = "-std=gnu11 -Wno-return-type -Wno-error=stringop-truncation";
  };

  buildPhase = ''
    export WORKSPACE="$PWD/ws"
    mkdir -p "$WORKSPACE"
    cp -r ${audkSrc}/* "$WORKSPACE/"
    chmod -R u+w "$WORKSPACE"

    # Provide brotli and openssl from nixpkgs (audk is fetched without submodules)
    rm -rf "$WORKSPACE/BaseTools/Source/C/BrotliCompress/brotli" \
           "$WORKSPACE/MdeModulePkg/Library/BrotliCustomDecompressLib/brotli" \
           "$WORKSPACE/CryptoPkg/Library/OpensslLib/openssl"
    cp -r ${brotli.src} "$WORKSPACE/BaseTools/Source/C/BrotliCompress/brotli"
    cp -r ${brotli.src} "$WORKSPACE/MdeModulePkg/Library/BrotliCustomDecompressLib/brotli"
    chmod -R u+w "$WORKSPACE/BaseTools/Source/C/BrotliCompress/brotli" \
                 "$WORKSPACE/MdeModulePkg/Library/BrotliCustomDecompressLib/brotli"
    mkdir -p "$WORKSPACE/CryptoPkg/Library/OpensslLib/openssl"
    tar --strip-components=1 -xf ${openssl_3_5.src} -C "$WORKSPACE/CryptoPkg/Library/OpensslLib/openssl"

    # Unused submodule include directories checked by EDK2 .dec parsers
    mkdir -p \
      "$WORKSPACE/MdePkg/Library/MipiSysTLib/mipisyst/library/include" \
      "$WORKSPACE/RedfishPkg/Library/JsonLib/jansson/src" \
      "$WORKSPACE/CryptoPkg/Library/MbedTlsLib/mbedtls/include/mbedtls" \
      "$WORKSPACE/CryptoPkg/Library/MbedTlsLib/mbedtls/library" \
      "$WORKSPACE/SecurityPkg/DeviceSecurity/SpdmLib/libspdm/include" \
      "$WORKSPACE/UnitTestFrameworkPkg/Library/CmockaLib/cmocka/include/cmockery"

    rm -rf "$WORKSPACE/OpenCorePkg"
    cp -r ${openCoreSrc} "$WORKSPACE/OpenCorePkg"
    chmod -R u+w "$WORKSPACE/OpenCorePkg"

    cd "$WORKSPACE"
    patchShebangs BaseTools/BinWrappers/PosixLike
    make -C BaseTools/Source/C AR=gcc-ar -j "$NIX_BUILD_CORES"
    make -C BaseTools/ImageTool -j "$NIX_BUILD_CORES"
    make -C BaseTools/MicroTool -j "$NIX_BUILD_CORES"

    export PACKAGES_PATH="$WORKSPACE"
    . ./edksetup.sh BaseTools

    for mod in \
      OpenCorePkg/Application/Bootstrap/Bootstrap.inf \
      OpenCorePkg/Application/OpenCore/OpenCore.inf \
      OpenCorePkg/Platform/OpenRuntime/OpenRuntime.inf \
      OpenCorePkg/Staging/OpenHfsPlus/OpenHfsPlus.inf
    do
      build -a X64 -b RELEASE -t GCC -p OpenCorePkg/OpenCorePkg.dsc -m "$mod" -n "$NIX_BUILD_CORES"
    done

    # Compile SSDT-EC-USBX adapted for QEMU q35 (\_SB.PCI0 instead of \_SB.PCI0.LPCB)
    sed 's/_SB_\.PCI0\.LPCB/_SB_.PCI0/g; s/\\_SB\.PCI0\.LPCB/\\_SB.PCI0/g' \
      OpenCorePkg/Docs/AcpiSamples/Source/SSDT-EC-USBX.dsl > SSDT-EC.dsl
    iasl SSDT-EC.dsl

    # Build ocvalidate to check generated config.plist against this OpenCore version
    UDK_PATH="$WORKSPACE" make -C OpenCorePkg/Utilities/ocvalidate -j "$NIX_BUILD_CORES"
  '';

  installPhase = ''
    mkdir -p $out/bin $out/share/opencore/EFI/BOOT $out/share/opencore/EFI/OC/ACPI $out/share/opencore/EFI/OC/Drivers
    cp OpenCorePkg/Utilities/ocvalidate/ocvalidate $out/bin/ocvalidate
    cp OpenCorePkg/Docs/Sample.plist $out/share/opencore/Sample.plist
    cp Build/OpenCorePkg/RELEASE_GCC/X64/Bootstrap.efi $out/share/opencore/EFI/BOOT/BOOTx64.efi
    cp Build/OpenCorePkg/RELEASE_GCC/X64/OpenCore.efi $out/share/opencore/EFI/OC/OpenCore.efi
    cp Build/OpenCorePkg/RELEASE_GCC/X64/OpenRuntime.efi $out/share/opencore/EFI/OC/Drivers/OpenRuntime.efi
    cp Build/OpenCorePkg/RELEASE_GCC/X64/OpenHfsPlus.efi $out/share/opencore/EFI/OC/Drivers/OpenHfsPlus.efi
    cp SSDT-EC.aml $out/share/opencore/EFI/OC/ACPI/SSDT-EC.aml
  '';
}
