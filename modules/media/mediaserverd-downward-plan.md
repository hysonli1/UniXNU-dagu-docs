# iPadOS 17.7.11 (21H461) Media Stack × SM8250-AC (`dagu`) Architecture & Hardware Audit

> Read-only audit completed; zero files modified, zero builds run, mounted 21H461 DMGs cleanly ejected.  
> Evidence sources: 21H461 OS DMG (`out/ipsw/21H461/044-76040-038.dmg`), SystemCryptex `dyld_shared_cache_arm64` (`out/ipsw/21H461/044-76034-038.dmg`), `out/ipsw/21H461/kernelcache.decompressed` (237 kexts, T8011 / `iPad7,1` / J120), stock `dagu` FDT (`.cache/device-dump-20261201/fdt.dts`), `package/Media/Video/firmware/venus.{mdt,b00..b19}`, Xiaomi SM8250 kernel (`refs/dagu/Xiaomi_Kernel_OpenSource`), and `UniXNU-dagu` code/docs.

---

## 1. iPadOS 21H461 Media Daemon Topology

iPadOS 17.7.11 (21H461) is mid-transition in Apple's `mediaserverd` decomposition. Feature flags in `/System/Library/FeatureFlags/Domain/` determine the exact active split:

| Feature Flag (21H461 OS DMG) | Value | Effect on Daemon Split |
|---|---|---|
| `CoreAudioServices/audiomxd` | `FeatureComplete` (**ON**) | Moves CoreAudio HAL, AudioSession, AudioQueue, AURemoteIO, SystemSound, Haptics, AirPlay audio out of `mediaserverd` into **`audiomxd`** |
| `CoreAudioServices/disable_mediaserverd` | *Absent* (**OFF**) | **`mediaserverd` remains KeepAlive** for Camera/Capture, CoreMedia admin, AirPlay sender, and fallback in-process codecs |
| `CoreMedia/SeparateCodecProcess` + `SeparateCodecProcess_MIGDecode` | `Enabled = 1` (**ON**) | Activates **`videocodecd`** for out-of-process `VTDecompressionSession` / `VTCompressionSession` |
| `CoreMedia/SeparatePlayerProcess` | `Enabled = 1` (**ON**) | Activates **`mediaplaybackd`** for AVPlayer / FigPlayer / Remaker / VideoCompositor |
| `CoreMedia/UseMediaparserd_*` | `Enabled = 1` (**ON**) | Activates **`mediaparserd`** for container/HLS/playlist/XML parsing |
| `AVConference/UseAvconferenced` | `Enabled = 1` (**ON**) | Moves FaceTime/conferencing media into **`avconferenced`** |
| `cameracaptured` | **Does NOT exist in 21H461** | Camera capture remains inside **`mediaserverd`** (`cameracaptured` is iOS 18+). `dietapplecamerad` is `_LimitLoadToVariant = IsDarwinOS` (factory/DarwinOS only) |

### Active Process Matrix (21H461, `com.apple.jetsamproperties.J120.plist`)

| Daemon | Binary | Responsibilities in 21H461 | Jetsam (`J120`) | Sandbox / Entitlements Highlights |
|---|---|---|---|---|
| **`audiomxd`** | `/usr/libexec/audiomxd` | **All Audio**: CoreAudio HAL host (`AudioServerPlugIn` loader), `AudioSession`, `AudioQueueServer`, `AURemoteIOServer`, `SystemSoundServer-iOS`, `driver-registrar`, `hapticd`, AirPlay audio routing | `ActiveSoft=1200 MiB`, `InactiveHard=50 MiB`, `Priority=140`, `ThreadLimit=75` | `temporary-sandbox`; 39 explicit `iokit-user-client-class` entries (`IOAudio2DeviceUserClient`, `IOPAudio*UserClient`, `AppleUSBHostInterfaceUserClient`, `IOAudioCodecsUserClient`, `IOBorealisOwlUserClient`, `AppleAVE2UserClient`, `AppleVideoToolboxParavirtualizationUserClient`, etc.) |
| **`mediaserverd`** | `/usr/sbin/mediaserverd` | **Camera / Capture** (`com.apple.coremedia.capturesession`, `capturesource`, `cameraviewfinder`, `capture.deferred.containermanager.xpc`), CMIO system-extension matching (`com.apple.cmio.registerassistantservice.system-extensions.matching`), AirPlay sender, legacy `com.apple.coremedia.{de,}compressionsession` | `ActiveSoft=-1` (unbounded), `InactiveHard=75 MiB`, `Priority=140`, `ThreadLimit=512` | Named Seatbelt profile **`seatbelt-profiles: ["mediaserverd"]`** + `com.apple.camera.iokit-user-access`, `com.apple.videotoolbox.{decode,encode}-in-process`, `com.apple.videotoolbox.hardwarevideodecoder` |
| **`videocodecd`** | `/usr/libexec/videocodecd` | **Out-of-process Video Codec**: `com.apple.coremedia.videocodecd.{decompressionsession,decompressionsession.xpc,compressionsession}` | `ActiveSoft=-1`, `Priority=140` (`EnablePressuredExit=1`) | `temporary-sandbox`; `iokit-user-client-class`: **`AppleD5500UserClient`**, **`AppleJPEGDriverUserClient`**, **`IOSurfaceAcceleratorClient`**, **`IOSurfaceRootUserClient`**, **`AppleVideoToolboxParavirtualizationUserClient`**, `AppleAVDUserClient`, `AppleProResUserClient`, `AppleVXD393UserClient`, `AGXDeviceUserClient`, `IOGPUDeviceUserClient`. **Notably MISSING `AppleAVE2UserClient`!** |
| **`mediaplaybackd`** | `/usr/libexec/mediaplaybackd` | Playback orchestration (`player.xpc`, `asset.xpc`, `videoqueue`, `videocompositor.xpc`, `remaker.xpc`, `figcontentkeysession.xpc`) | `ActiveSoft=2500 MiB`, `InactiveHard=25 MiB`, `Priority=140`, `ThreadLimit=512` | `temporary-sandbox`; has `AppleD5500UserClient`, `AppleAVE2UserClient`, `AppleJPEGDriverUserClient`, `IOSurfaceAcceleratorClient`, `AppleVideoToolboxParavirtualizationUserClient`, `IOMobileFramebufferUserClient`, `AGXDeviceUserClient` |
| **`mediaparserd`** | `/usr/libexec/mediaparserd` | Sandboxed container/HLS/PSSH/XML demuxer | `ActiveSoft=1600 MiB`, `InactiveHard=10 MiB`, `Priority=90` | No HW codec IOKit needed |
| **`avconferenced`** | `/usr/libexec/avconferenced` | FaceTime / AVConference realtime A/V transport | `ActiveSoft=1024 MiB`, `InactiveHard=25 MiB`, `Priority=140`, `ThreadLimit=512` | Uses `videocodecd` / `audiomxd` / `mediaserverd` |
| **`bluetoothaudiod`** | Companion to `bluetoothd` | Bluetooth A2DP/HFP/LE Audio transport behind `BTAudioHALPlugin.driver` | `ActiveSoft=12 MiB`, `InactiveHard=12 MiB`, `Priority=120` | XPC peer of `BTAudioHALPlugin` (`BTAudioXpcConnection`) |

---

## 2. Downward Interface Matrix (21H461)

### 2.1 Audio Subsystem (hosted in `audiomxd`)

| Path | Userland Framework / HAL Plug-in | Downward IOKit / XPC / Mach Interface | Stock 21H461 Kext(s) | Required ADT / IORegistry Nodes |
|---|---|---|---|---|
| **Built-in Speakers & Mic (Apple native)** | `CoreAudio.framework` → `/System/Library/Audio/Plug-Ins/HAL/BuiltinAudioPlugin.driver` → `AudioServerDriverTransports_IOA2` & `_IOP` | `IOServiceMatching("IOAudio2Device")` → `IOAudio2DeviceUserClient`; IOP path: `IOPAudioIOBufferDevice`, `IOPAudioLPMicDevice`, `IOPAudioIsolatedIOBufferDevice`, `IOPAudioClientManagerDevice`, `IOPAudioVoiceTriggerDevice` | `IOAudio2Family`, `AppleEmbeddedAudio` (740.41), `AppleCSEmbeddedAudio`, `AppleARMIISAudio`, `AppleCS42L83Audio`, `AppleCS46L10Audio`, `AppleT8011PDMAudio`, `AppleAE2Audio`, `AppleHawkingAudio`, `IOBorealisOwl` | Apple MCA/I2S/Codec ADT nodes |
| **Built-in Speakers & Mic (`dagu` LIVE path)** | `CoreAudio` (`audiomxd`) → union-mounted `/System/Library/Audio/Plug-Ins/HAL/DaguAudio.driver` ([DaguAudioPlugIn.c](file:///Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/UniXNU-dagu/hal/DaguAudioPlugIn.c), [Info.plist](file:///Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/UniXNU-dagu/hal/Info.plist)) | `IOServiceMatching("DaguAudio")` → `DaguAudioUserClient` ([DaguAudioService.cpp](file:///Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/UniXNU-dagu/package/Audio/hal/DaguAudioService.cpp)): `clientMemoryForType(0=control, 1=out_ring, 2=in_ring)`, selectors `0..3` (start/stop out/in), `sel 4` (19.2 MHz CoreAudio host-clock dyld-cache patch) | Native kernel archive `libDaguAudio.a` + `libDaguAudioHal.a` | `NativeSandboxGrantProcess = "audiomxd,mediaserverd"`, `IOUserClientClass = "DaguAudioUserClient"` on `DaguAudio` IOService; `audio-addon=1` union-mount (`dagu-audio-addon-mount.patch`) + Owner TrustCache CDHash |
| **Bluetooth Audio (A2DP / HFP SCO / LE Audio)** | `/System/Library/Audio/Plug-Ins/HAL/BTAudioHALPlugin.driver` | XPC (`BTAudioXpcConnection`) → `bluetoothd` / `bluetoothaudiod` (no direct audio kext; HCI goes over `kern_control "com.apple.uart.sk.bluetooth"` + Skywalk kpipe `"com.apple.kpipe.uart.bluetooth"`). Note: HFP SCO audio either goes over HCI-SCO packets or PCM/SLIMbus (`btfmslim_codec`) | `bluetoothd` + QCA6390 UART Skywalk ([DaguBtSkywalk.cpp](file:///Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/UniXNU-dagu/package/Bluetooth/DaguBtSkywalk.cpp)) | ADT `/bluetooth` node (`dts/dagu.dts:47-55`), `kern.qbt_{boot,firmware,power_on}`, `bt-addon=1` (`BlueTool` + `QcaBTType0.dylib`) |
| **USB Audio (UAC1/2/3)** | `/System/Library/Audio/Plug-Ins/HAL/AppleUSBAudio.driver` → `IOUSBHost.framework` | `IOUSBHostDevice` / `IOUSBHostInterface` / `IOUSBHostPipe` → `AppleUSBHostInterfaceUserClient` (isochronous transfers in userspace inside `audiomxd`) | `IOUSBHostFamily`, `AppleUSBXHCI`, `AppleUSBAudio`, `AppleUSBMike` | Requires **USB Host mode** (`IOUSBHostFamily` / XHCI); currently dagu only has USB Device/Peripheral mode (`DaguUsbCdc` / `usbmux`) |
| **AirPlay / CarPlay / TimeSync** | `AirPlayHalogen.driver`, `CarPlayHalogen.driver`, `OctaviaHalogen.driver`, `AppleTimeSyncAudioClock.driver` | Virtual HAL devices over Wi-Fi/TCP/UDP + `audioclocksyncd` | Network (`Wi-Fi`) + `TimeSync` | Wi-Fi operational (`wifi-addon=1`) |

---

### 2.2 Video Decode, Encode, JPEG & Scaler/CSC Subsystems

#### Exact 21H461 `dyld_shared_cache` Plugin Inventory & Downward Targets

| Function | Userland Plugin (21H461 DSC) | Downward IOKit Service → UserClient | Stock 21H461 Kext | Required IORegistry / ADT Properties & ABI Summary |
|---|---|---|---|---|
| **H.264 & HEVC Decode (Primary Native Path)** | `VideoToolbox` (`videocodecd` / `mediaplaybackd`) → `/System/Library/VideoDecoders/H264H8.videodecoder` (220.6.1) | `IOServiceMatching("AppleD5500")` → `AppleD5500UserClient` | `com.apple.driver.AppleD5500` (220.6.1) | **8 externalMethods** byte-verified ([AppleD5500Abi.h](file:///Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/UniXNU-dagu/package/Media/Video/include/AppleD5500Abi.h)): `sel0` Create (`0x110/0x48`), `sel1` Destroy (`0x4/0x84`), `sel2` DecodeFrame (`0x858/0x410`), `sel3` MapPB (`0x8/0x4`, dw0≥`0x81`), `sel4` UnmapPB (`0x4/0x4`), `sel5` SetCrypt (`0x18/0x4`), `sel6` reserved (`0x4/0x4`), `sel7` SetCallback (async, `0x10/0x4`). **HEVC gated by IORegistry boolean `HEVCSupported = true`**. Do **NOT** put Apple `vxd,s5l8920x` in DT (would trigger stock `AppleD5500` kext to touch Qcom MMIO). |
| **MPEG-4 Visual Decode** | `/System/Library/VideoDecoders/MP4VH8.videodecoder` (220.6.1) | `IOServiceMatching("AppleD5500")` → `AppleD5500UserClient` | `com.apple.driver.AppleD5500` (220.6.1) | Shares `AppleD5500` service; software fallback `VCPMP4V.videodecoder` also exists |
| **AV1 / H.263 Decode** | `/System/Library/VideoDecoders/AV1SW.videodecoder` + `/System/Library/VideoDecoders/AV1SW.metallib`; `VCH263.videodecoder` | **No video kext** — CPU + Metal (`AGXAccelerator`) | None (uses GPU Metal) | Works out-of-box via Adreno 650 Metal bridge |
| **H.264 & HEVC Encode (Native Apple Path)** | `/System/Library/VideoEncoders/H264H9.videoencoder` (760.31.1) & `/System/Library/VideoEncoders/H9.videoencoder` (760.31.1, `com.apple.videotoolbox.videoencoder.hevc`) | `IOServiceMatching("AppleAVE2Driver")` → `AppleAVE2UserClient` (`AppleAVEVA_CheckPlatform`, `DriverCreate/PreInit/Init/EncodeFrame/CompleteFrames/Stop/Delete`) | `com.apple.driver.AppleAVE2` (760.31.1). (**Note**: NO `AppleVXE380` in 21H461!) | Complex proprietary AVE2 shared-memory control structs + `IOPIPC` + **⚠️ `AppleAVE2UserClient` is NOT in `videocodecd` entitlements** (only in `mediaplaybackd`, `audiomxd`, and `mediaserverd` seatbelt) |
| **Paravirtualized Decode + Encode + JPEG (CRITICAL NEW FINDING)** | `VideoToolbox.framework` (`ParavirtualizedVideoDecoder`, `ParavirtualizedVideoEncoder`, `VTParavirtualizedJPEGSession`) → **`VideoToolboxParavirtualizationSupport.framework`** (31.5.5) | `IOServiceMatching("AppleVideoToolboxParavirtualizationDriver")` → **`AppleVideoToolboxParavirtualizationUserClient`** | *No kext in 21H461 kernelcache* — **but userland framework + entitlements ARE PRESENT in 21H461!** | **5-selector transport** (`IOConnectCallScalarMethod`/`StructMethod` + `IOSharedDataQueue` + notification port 0, FigAtom `'vtpv'` messages + IOSurface IDs; full reference in [VtParavirt.cpp](file:///Users/lihaisong/Desktop/work/unixnu/refs/other/SM8550_UniXNU-sheng-UniXNU/drivers/QcomIris/kernel/VtParavirt.cpp)). **Entitled in ALL THREE of `videocodecd`, `mediaplaybackd`, `audiomxd`!** Handles `paravirtualized:com.apple.videotoolbox.videoencoder.ave.{hevc,avc}`, decoders, and JPEG without reverse-engineering `AppleAVE2`! *(Must verify on live 21H461 whether `VTParavirtualizationIsRunningInGuest` overrides `AppleD5500` per-process when both services are published.)* |
| **Hardware JPEG Decode & Encode** | `/System/Library/VideoDecoders/JPEGH1.videodecoder`, `/System/Library/VideoEncoders/JPEGH1.videoencoder`, `AppleJPEG.framework` | `IOServiceMatching("AppleJPEGDriver")` → `AppleJPEGDriverUserClient` | `com.apple.driver.AppleJPEGDriver` (6.6.2) | Properties: `AppleJPEGNumCores`, `AppleJPEGRequiresMCUAlignment`, `AppleJPEGSupports12BitsFormat`, `AppleJPEGSupportsDCTScaling` (falls back to CPU `AppleJPEG` cleanly when absent) |
| **Hardware Scaler / CSC** | `AppleJPEG.framework` (`IOSAPlugin`), `VideoToolbox`, `CMCapture`, `CoreVideo` (`IOSurfaceAccelerator`) | `IOServiceMatching("AppleM2ScalerCSCDriver")` → `IOSurfaceAcceleratorClient` | `com.apple.driver.AppleM2ScalerCSCDriver` (265.0.0) | Property `IOSurfaceAcceleratorCapabilitiesDict` (min/max dims, 420/422/10-bit/12-bit/HDR/rotation/tiling). When absent, Metal/CPU fallback (`NativeMetalYCbCr`) handles YCbCr→RGB |

> **Correction to earlier M0 assumption (`package/Media/Video/ARCHITECTURE.md` §1.1 / `PLAN.md` D2):**  
> 21H461's **kernelcache** indeed has no `AppleAVD`/`AppleVXD`/`AppleVXE380`/`ParavirtDriver` kext, so `AppleD5500` remains the right native-kext-spoofing choice for Decode (already built through M1). However, 21H461's **userland** *does* ship `VideoToolboxParavirtualizationSupport.framework` AND grants `AppleVideoToolboxParavirtualizationUserClient` to `videocodecd`, `mediaplaybackd`, and `audiomxd`. This opens a vastly cleaner route for **Video Encode** (and optionally JPEG / unified codec transport) than reverse-engineering `AppleAVE2Driver`.

---

### 2.3 Camera Subsystem (hosted in `mediaserverd`)

| Path | Userland Framework / Plugin | Downward IOKit / XPC Interface | Stock 21H461 Kext | Required ADT / IORegistry / Architecture |
|---|---|---|---|---|
| **Built-in Camera (Apple ISP Path)** | App (`AVFCapture`) → XPC `com.apple.coremedia.{capturesession,capturesource,cameraviewfinder}` → `mediaserverd` → `CMCapture.framework` (`BWFigCaptureDeviceVendor`) → **`/System/Library/MediaCapture/H9ISP.mediacapture`** (7.8.0, `H9ISPCaptureDeviceCreate`) | `IOServiceMatching("AppleH9CamIn")` / `AppleH9CameraInterface` → **`AppleH9CamInUserClient`** (`CISP_CMD_CH_*` commands, YUV+META IOSurface queues, `AppleDieTempController`, `H9ISPMotionManager`) | `com.apple.driver.AppleH9CameraInterface` (7.8.0) (**H9**, NOT H10/H13) | **Extremely heavy private ABI**: `H9ISP.mediacapture` expects Apple's H9 ISP RTOS command protocol (`CISP_CMD_CH_CAMERA_CONFIG_SELECT`, `CISP_CMD_CH_FACE_DETECTION_CONFIG_GET`, PDAF `PixelEngine`, `SensorNVM`, OIS/Actuator, bracketed/time-machine capture, proprietary YUV+META binary metadata blobs). Impractical to spoof at `AppleH9CamIn` level. |
| **External / Virtual Camera (`CMIOExtension` Path — iPadOS 17!)** | `CMCapture.framework` (`BWFigCaptureDeviceVendor`: `_updateCMIOExtensionDevices`, `CMIOExtensionFigCaptureStream`, `cs_getBackingsForBuiltInAndExternalCameras`) ↔ `CoreMediaIO.framework` (`CMIOExtensionProviderServer`) | Mach/XPC **`com.apple.cmio.registerassistantservice.system-extensions`** (+ `.matching` published by `mediaserverd`) → `CMIOExtensionProvider` appex/daemon (delivers `CMSampleBuffer` / `CVPixelBuffer` backed by `IOSurface`!) | **Zero private Apple ISP kext needed!** Uses custom kernel camera driver (or UVC via `IOUSBHost`) → our `CMIOExtension` provider | Standard documented Apple `CMIOExtension` API (`CMIOExtensionPropertyProviderDevices`, `DeviceStreams`, `StreamActiveFormatIndex`, `DefaultStreamFormat`). Already wired into 21H461 `mediaserverd` (`com.apple.cmio.uvcassistantextension` & `com.apple.cmio.samplecaptureextension` in `jetsamproperties.J120.plist`). **Caveat:** `AVCaptureDevice.DiscoverySession` sees CMIOExtension cameras as `.external` (iPadOS 17 FaceTime / third-party apps / Photo Booth support `.external`; stock Camera.app historically filters for built-in wide/front unless patched or hooked at `CMCapture` / `H9ISP.mediacapture` level). |

---

## 3. Xiaomi Pad 5 Pro 12.4 (`dagu`, SM8250-AC / Kona) Hardware Capability Matrix

### 3.1 Audio Hardware (`dagu`)

| Component | Exact Physical Hardware (verified in `.cache/device-dump-20261201/fdt.dts` & `_work/modules/audio/`) | Current Status on UniXNU-dagu | Remaining Work / Gaps |
|---|---|---|---|
| **Quad Speakers** | **4× Cirrus Logic CS35L41 (Rev B2)**: `BR` (`SE1@0x40`, rst GPIO 6), `BL` (`SE1@0x41`, rst GPIO 62), `TL` (`SE3@0x41`, rst GPIO 78), `TR` (`SE3@0x43`, rst GPIO 144) on **Tertiary TDM** (`LPASS_BE_TERT_TDM_RX_0/1`, TLMM WEST 133/134/135/137, 48 kHz / S16_LE, `L=BL+TL`, `R=BR+TR`) | ✅ **LIVE-VERIFIED** (`v15d`/`v16c`): ADSP PAS 1 (`0x8bb00000+37 MiB`), GLink `apr_audio_svc`, Q6AFE, CoreAudio `DaguAudio.driver` + 19.2 MHz clock patch | Optional polish: CS35L41 Halo DSP `.wmfw`/`.bin` speaker protection & EQ tuning, dynamic L/R channel rotation with display orientation (0°/90°/180°/270°), hardware volume curve/mute polish |
| **Quad Analog Microphones** | **4× WCD938x analog mics** (`ADC1/AMIC1` main, `ADC2`, `ADC3`, `ADC4/AMIC5` secondary) → TX SoundWire `swr2` (`wcd938x-tx-slave@0xd01170223`) → Bolero TX Macro DEC0 → `TX_CODEC_DMA_TX_3` (no Bolero LPI DMIC populated) | ✅ **LIVE-VERIFIED** (`v18d`/`v18e`): all 4 mics capture (`audio.mic 0..3`), CoreAudio HAL input stream + true full-duplex (`audio.cap` + `audio.tone` concurrent) | Expose stereo/multi-mic selection or beamforming/AEC gain tuning; verify live mic input inside real apps (FaceTime/Safari WebRTC/third-party recorder) |
| **Bluetooth Audio (QCA6390)** | QCA6390 on GENI SE6 UART (`0x998000`, SPI 607, 3.2 Mbps) + SLIMbus `slim@3ac0000` (`btfmslim_codec: qca6390`, `fdt.dts:2723-2742`) | 🟡 **Partial**: BT Phase C-1 (`v75`) Skywalk kpipe `com.apple.kpipe.uart.bluetooth` works; C-2 (`BlueTool` + `QcaBTType0.dylib` union-mount) & C-3 (pairing) pending | Complete BT C-2/C-3 → **A2DP** works purely over ACL/L2CAP via `BTAudioHALPlugin` (`bluetoothd`/`bluetoothaudiod`, zero extra audio kext!). **HFP SCO** requires either HCI-over-UART SCO routing or SLIMbus (`btfmslim_codec`) + ADSP SLIM_7 routing |
| **USB-C Audio (Analog & Digital)** | Analog USB-C mux **`qcom,fsa4480-i2c` @ `0x42`** on QUPv3 wrap2 (`fdt.dts:33905`) + WCD938x RX (`wcd938x-rx-slave@0xd01170224`); Digital USB-C UAC1/2/3 via DWC3 (`0x0a600000`) | ❌ **Not implemented** (DWC3 currently Peripheral-only for CDC+usbmux) | USB digital audio needs XHCI **USB Host mode** (`IOUSBHostFamily`) so stock `AppleUSBAudio.driver` works; USB-C analog adapter needs `fsa4480` + WCD938x RX/HPH path |
| **DisplayPort Audio** | `sde_dp: qcom,dp_display@ae90000` (`status = "ok"`, `fdt.dts:30857`) | ❌ **Not implemented** | Needs DP Alt-Mode + SDE DP driver + ADSP `DISPLAY_PORT_RX` |
| **Haptics / Linear Motor** | `awinic,aw8697_haptic@5a` is `status = "disabled"` (`fdt.dts:33538-33568`) | ⛔ **Physically absent** on `dagu` | N/A (do not implement) |

### 3.2 Video Decode & Encode Hardware (`dagu` — SM8250-AC IRIS2 / Venus)

Verified from `refs/dagu/Xiaomi_Kernel_OpenSource/techpack/video/msm/vidc/msm_vidc_platform.c` (`kona_data`, `kona_capabilities` L794–975, `kona_ubwc_data` L1864–1905), `msm_vdec.c`/`msm_venc.c`, and **`package/Media/Video/firmware/venus.{mdt,b09,b10}`** (already extracted on disk! `venus.mdt`: ELF32, 20 phdrs, LOAD span `0x0f500000..0x0f9ff020` = **4.996 MiB ≤ 5 MiB carveout**):

| Capability | SM8250-AC IRIS2 Hardware & Firmware Spec | 21H461 Mapping & Status |
|---|---|---|
| **HW Window / PIL / SMMU / IRQ** | `vidc@aa00000` (1 MiB), `videocc@abf0000` (64 KiB, `mvs0c@0xabf0bf8` → `mvs0@0xabf0d18`), `venus@aab0000` (PAS 9, carveout `0x86e00000` 5 MiB no-map), **GIC SPI 174 / INTID 206** level-high, `apps_smmu` **`venus_ns` SID `0x2100`**, 4 VPP pipes (`num_vpp_pipes=4`), clocks 240/338/366/444 MHz | 🟡 **M1 code compiled & linked into `kernel.macho`** (`libDaguVideo.a`, 1,667 host checks PASS), **`venus.mdt`+`.b00..b19` NOW PRESENT in `package/Media/Video/firmware/`** → ready for M1 hardware boot test! |
| **HW Decode Codecs** | **H.264** (up to Level 6.1), **HEVC** (Main & Main10 10-bit, up to Level 6.1), **VP9** (8-bit & 10-bit, `vp9d` confirmed in `venus.b09`), **VP8** (up to 4K@120), **MPEG-2** (up to 1080p@30) | **H.264 & HEVC**: map to `AppleD5500` (`H264H8.videodecoder`, `HEVCSupported=true`). **VP9/VP8**: HW-capable on IRIS2, but 21H461 has no native VP9 HW decoder plugin (`WebCore` uses SW libvpx unless exposed via VT paravirt/custom decoder). **AV1**: NOT in IRIS2 silicon → handled by 21H461 `AV1SW.videodecoder` + Metal |
| **HW Encode Codecs** | **H.264** (up to Level 6.0, 160 Mbps CABAC, 1 B-frame, 6 Hier-P layers, 2 LTR, lossless ≤4K), **HEVC** (up to Level 6.0, 160 Mbps, 8-bit & 10-bit, HEIC grid tiles up to 16384×16384), **VP8** (up to 4K@60, 74 Mbps) | ❌ **No driver yet**. Target either **`AppleVideoToolboxParavirtualizationDriver`** (recommended, entitled in `videocodecd`+`mediaplaybackd`) or `AppleAVE2Driver` |
| **Max Resolution / Throughput** | Decode & Encode: **up to 8192×4320 (8K)** (`138,240` MB/frame), `7,833,600` MB/s (= **8K@30 / 4K@120 / 1080p@960**; `venus.b09` caps single-session encode at **4K@60** `"exceeds the maximum encoding capability of 4K60"`), max bitrate 220 Mbps dec / 160 Mbps enc | Far exceeds `dagu` 2560×1600@120 Hz panel & iPad7,1 expectations |
| **Pixel Formats** | Confirmed in both `msm_vdec.c`/`msm_venc.c` and `venus.b09` strings: **NV12 Linear**, **NV21 Linear**, **NV12 UBWC**, **P010 Linear (10-bit)**, **TP10 (YUV420_TP10)**, **TP10 UBWC** | **NV12 Linear (`420v`/`420f`)** is ideal for M3/M4: direct match for `IOSurface` + `NativeMetalYCbCr` + `dpu-scanout=2`. **P010 Linear (`x420`)** enables 10-bit HDR10 HEVC decode later |
| **Hardware JPEG** | **NOT inside IRIS2/Venus** — SM8250 has a separate Camera-domain JPEG block: **`cam_jpeg_enc@ac53000`** (encode) + **`cam_jpeg_dma@ac57000`** (scale/DMA), SMMU SIDs `0x2040/0x2440` (`fdt.dts:32787-32831`). **No HW JPEG decoder** | Optional/low priority: CPU `AppleJPEG` is already fast on SM8250 Cortex-A77; HW `cam_jpeg_enc` only matters if doing high-burst camera JPEG capture |
| **Unsupported / Optional** | **No ProRes HW**, **No AV1 HW**, **No Dolby Vision RPU/EL HW** (Dolby Vision Profile 5/8 base layer is HEVC 10-bit, RPU metadata tone-mapping must be SW/Metal), **No secure DRM playback** (TZ secure SIDs skipped; Widevine/FairPlay keyladder absent) | Acceptable — standard SDR/HDR10 H.264/HEVC + SW AV1 cover 99% of playback |

### 3.3 Camera Hardware (`dagu` — SM8250-AC Spectra 480 / CAMSS)

Verified from `.cache/device-dump-20261201/fdt.dts` (`L31350-32860`, `L39418-39556`):

| Hardware Block | Exact Stock `dagu` DT Details (`fdt.dts`) | Notes |
|---|---|---|
| **3 Physical Camera Sensors** | 1. **Rear Wide (`cam-sensor@0`, `fdt.dts:31609`)**: `cam_cci0` master 0, **`csiphy-sd-index = 1`** (`ac6c000`), `MCLK0`/`RESET0` (GPIO 94/93), `camera_wide_vana_ldo` (GPIO 31), **`actuator@0`** (VCM AF, `cam_vaf` 3.1 V), **`eeprom@0`**, **`camera-flash@0`** (LED flash+torch, `fdt.dts:39418`), yaw `180°`, roll `90°`<br>2. **Rear Depth (`cam-sensor@1`, `fdt.dts:31679`)**: `cam_cci0` master 1, **`csiphy-sd-index = 0`** (`ac6a000`), `MCLK1`/`RESET1` (GPIO 95/26), `camera_depth_vana_ldo` (GPIO 82), `eeprom@1`, fixed focus, yaw `180°`, roll `90°`<br>3. **Front (`cam-sensor@2`, `fdt.dts:31818`)**: `cam_cci1` master 1, **`csiphy-sd-index = 4`** (`ac72000`), `MCLK3`/`RESET3` (GPIO 97/109), `camera_front_vana_ldo` (GPIO 84), `eeprom@2`, fixed focus, yaw `0°`, roll `270°` | *(Note: Sensor IC model names are probed dynamically at runtime by Qualcomm CamX userspace over CCI I2C, not hardcoded in `fdt.dts`; physical Xiaomi Pad 5 Pro 12.4 specs are 50 MP rear wide + 2 MP rear depth + 20 MP front — exact I2C slave IDs & chip IDs must be read from `/vendor/lib64/camera/com.qti.sensormodule.*.bin` or live CCI probe.)* |
| **CSI-2 & CCI** | 6× `csiphy-v1.2.1` (`0xac6a000..0xac74000`, active: 0, 1, 4), 2× `cam_cci` (`0xac4f000` SPI `0x1cc`, `0xac50000` SPI `0x10f`) | CCI is standard Qcom camera I2C; CSIPHY + CSID (`csid480` / `csid-lite480`) capture MIPI CSI-2 RAW Bayer frames |
| **IFE / VFE (Front-End ISP)** | 2× full **`vfe480`** (`ife0@acb4000`, `ife1@acc3000`, SPI `0x1d1`/`0x1d3`) + 2× **`vfe-lite480`** (`ife-lite0@acd9000`, `ife-lite1@acdb200`, SPI `0x1d5`/`0x168`), `cam-cpas@ac40000`, `cam-cdm0@ac4d000`; SMMU `msm_cam_smmu_ife` (8 SIDs: `0x800..0xc41`) | **Key architectural leverage**: `ife-lite` (or `ife` RDI path) can dump raw MIPI Bayer frames straight to DDR **without booting ICP/BPS/IPE**! Full `vfe480` also has hardware Bayer→YUV demosaic (PIX/RDI) |
| **ICP / BPS / IPE (Back-End ISP)** | **`cam_a5@ac00000`** (ARM Cortex-A5 ICP MCU, loads **`CAMERA_ICP.elf`** into `pil_camera_region@86200000` 5 MiB no-map, SPI `0x1cf`), **`cam_bps@ac7a000`** (Bayer Processing Segment), **`cam_ipe0@ac9a000`** (Image Processing Engine), SMMU `msm_cam_smmu_icp` (14 SIDs: `0x2000..0x24e2`) | Heavy firmware + proprietary HFI/CDM register packets + Xiaomi CamX 3A tuning blobs |
| **Auxiliary Camera HW** | **`cam_jpeg_enc@ac53000`** + `cam_jpeg_dma@ac57000`, **`cam_fd@ac5f000`** (`fd600` Face Detection, SPI `0x1ce`), LRME | Optional; not needed for MVP camera |
| **Unsupported / Out of Scope** | No LiDAR / TrueDepth Pearl IR / Face ID, no OIS on `dagu`, no Apple private ISP 3A/Smart HDR/Deep Fusion/Photonic Engine | Must use simple SW/Metal 3A (AE/AWB + VCM contrast AF) |

---

## 4. Recommended Phased Master Plan

### Track A: Video Subsystem (Highest Value, Unblocked Right Now)

> **2026-12-13 实机最新进展（v129 已验证）**：
> - `video.bringup` 全链路实机通过：**323 ms** 完成供电/时钟 + `apps_smmu@15000000` CB=71（SID `0x2100`）+ `PAS 9` + `Device-nGnRnE` 非缓存 HFI 队列 + GIC INTID 206 中断 + `SYS_INIT_DONE`（2 ms，`err=0, props=77`）+ 真实固件版本号 **`"14:VIDEO.VPU.1.0-00113-PROD-1 ... :CRM"`** + **`SESSION_INIT_DONE sid=1 err=0`**。
> - `video.selftest` 在 `ConfigureDecode()` 阶段定位到 5 处 SM8250-AC IRIS2 协议差异（v130 修复冲击首帧硬解）：① 硬件最小分辨率 `96×96`（原 `64×64` 触发 `0x1008`，改 `128×128`）；② `FRAME_SIZE` 作用于 `HFI_BUFFER_INPUT`；③ `HFI_BUFFER_OUTPUT` 仅支持 `NV12_UBWC`，线性 `NV12` 走 `OUTPUT2` + `VDEC_MULTI_STREAM`；④ `FRAME_RATE` 仅用于编码器，解码器不发；⑤ SM8250 IRIS2 采用宿主侧计算内部缓冲（`SCRATCH`/`SCRATCH_1`/`PERSIST_1`），不可发 `GET_PROPERTY(BUFFER_REQUIREMENTS)`（触发 `SYS_ERROR 0xdeadbead`）。

1. **Video M1 — 实机冷启动 + 离线 128×128 H.264 首帧硬解自测（收尾中，v130）**
   - 按 `msm_vdec.c` 对齐 `ConfigureDecode()` 与内部缓冲（`SCRATCH`/`SCRATCH_1`/`PERSIST_1`），在实机跑通 `video.selftest` 输出真实非零像素帧（`fault=0`, `wd=0`）。
2. **Video M2 — `AppleD5500` / `AppleD5500UserClient` IOKit Service**
   - Implement `package/Media/Video/services/` publishing IOService `"AppleD5500"` (`IOUserClientClass = "AppleD5500UserClient"`, `HEVCSupported = true`, `NativeSandboxGrantProcess = "videocodecd,mediaplaybackd,mediaserverd"` — verify exact `videocodecd` entitlement/sandbox acceptance).
   - Wire all 8 selectors from [AppleD5500Abi.h](file:///Users/lihaisong/Desktop/work/unixnu/unixnu-dagu/UniXNU-dagu/package/Media/Video/include/AppleD5500Abi.h) (including `sel7` async `wakePort` callback and `sel3/sel4` `>= 0x81` guard). Keep `dts/dagu.dts` free of Apple `vxd,*` compatibles.
3. **Video M3 — Stateful H.264 & HEVC Decode Sessions + DPB + SMMU Stage-1**
   - Map `IOSurface` physical pages into Venus `apps_smmu` SID `0x2100` 32-bit IOVA window (reuse `IOBufferMemoryDescriptor` / explicit lease model from D-025 so Jetsam kills of `videocodecd` never trigger `pmap_assert_free`).
   - Handle `SEQ_CHANGED` buffer renegotiation, DPB reference pool sizing, Annex-B conversion (`codec/AnnexBConverter.cpp`), and query `HFI_PROP_DECODE_ORDER_OUTPUT` (`0x0300015b`).
4. **Video M4 — NV12 Linear Zero-Copy Output → `IOSurface` → DPU/Metal**
   - Output **NV12 Linear (`420v`/`420f`)** directly into client `IOSurface` backing pages, run `dc civac` / cache maintenance, **increment `IOSurface` seed** (mandatory — `OfflineMetalFrontend.mm:311` early-returns on stale seed!), and deliver to `dpu-scanout=2` / `NativeMetalYCbCr` (mind `MAX_IN_FLIGHT_YCBCR = 3`).
   - Optional M4.5: Add **P010 Linear** (`x420`) 10-bit HEVC decode support.
5. **Video M5 — Hardware Video Encode (H.264 & HEVC) via Paravirt Spike First**
   - **Recommended path**: Before touching `AppleAVE2Driver`, run a 1-day feasibility spike publishing `AppleVideoToolboxParavirtualizationDriver` (`AppleVideoToolboxParavirtualizationUserClient`, 5 selectors, modeled on `QcomIris/kernel/VtParavirt.cpp`) gated by a boot-arg.
   - Verify on live 21H461: (a) does `videocodecd` open it with zero sandbox patches (entitlement already present!), (b) can we route Encode via paravirt while keeping Decode on `AppleD5500` (or route both Decode+Encode+JPEG cleanly through paravirt)?
   - Only fall back to `AppleAVE2Driver` if 21H461's paravirt encoder path has an OS-version/guest gate that blocks it (note: `AppleAVE2Driver` would additionally require `NativeSandboxGrantProcess` for `videocodecd` because `videocodecd` lacks `AppleAVE2UserClient`).

---

### Track B: Audio Subsystem (Closing Remaining Gaps)

Core built-in audio (4× CS35L41 speakers + 4× WCD938x mics + CoreAudio HAL full-duplex) is **already live-verified (M2 closed)**. Remaining gaps in priority order:

1. **Audio G1 — Bluetooth A2DP Audio (High ROI, Zero New Audio Kext)**
   - Unblocked as soon as **BT Phase C-2 & C-3** (`BlueTool` + `QcaBTType0.dylib` union-mount + pairing) land. `BTAudioHALPlugin.driver` talks pure XPC to `bluetoothd`/`bluetoothaudiod` and streams A2DP over ACL HCI.
   - Verify `audiomxd` ↔ `bluetoothd` XPC and AirPods/BT speaker playback; defer HFP SCO (needs HCI-SCO or SLIMbus `btfmslim_codec`) to G1.5.
2. **Audio G2 — Built-in Audio Quality & Ergonomics**
   - App-level mic verification (Safari WebRTC / FaceTime / 3rd-party recorder) + gain/noise-floor calibration across `mic0`/`mic3` (and optional dual-mic stereo).
   - Dynamic 4-speaker L/R remixing on orientation change (sync with M4 landscape rotation) + optional CS35L41 Halo DSP protection firmware.
3. **Audio G3 — USB-C Audio (Deferred / Depends on USB Host)**
   - Digital USB-C DAC/headset (`AppleUSBAudio.driver`) requires bringing up **XHCI USB Host mode** (`IOUSBHostFamily`), which conflicts with the single DWC3 controller currently locked in Peripheral mode for `usbmux`/CDC debugging. Only pursue after Wi-Fi/SSH debugging replaces wired CDC or dual-role OTG switching is built.
   - Analog USB-C (`fsa4480` @ `0x42` + WCD938x RX) is optional niche work.

---

### Track C: Camera Subsystem (Feasibility & Minimal Viable Path)

**Core Feasibility Verdict**: Spoofing Apple's native **`AppleH9CamIn` (`H9ISP.mediacapture`)** is **not recommended** — it requires emulating Apple's undocumented H9 ISP RTOS command/metadata protocol, PDAF engine, and 3A state machine.

Instead, there are **two realistic paths**, ordered from lowest-risk MVP to full native integration:

1. **Camera C0 — Sensor & CCI Hardware Discovery (Low Risk, 1–2 days)**
   - Extract `/vendor/lib64/camera/com.qti.sensormodule.*.bin` from stock `vendor` partition (or probe `cam_cci0@ac4f000` / `cam_cci1@ac50000` in kernel after enabling `camera_{wide,front}_vana_ldo` + `MCLK0/3` + `RESET0/3`) to lock down exact sensor ICs, I2C addresses, and register init sequences for **Front (`cam-sensor@2`, CSIPHY4)** and **Rear Wide (`cam-sensor@0`, CSIPHY1)**.
2. **Camera C1 — Minimal Kernel Raw Capture (`CSIPHY` + `CSID-Lite` + `IFE-Lite` RDI, NO ICP!)**
   - Power `camcc` + `csiphy4` (front fixed-focus first — avoids VCM actuator complexity) + `csid-lite0` + `ife-lite0` (RDI mode) + `msm_cam_smmu_ife` stage-1 CB.
   - Capture 10-bit RAW Bayer frames into `IOSurface`-compatible DMA ring buffers; verify non-zero frame dumps via USB console (`cam.snap`).
3. **Camera C2 — Metal Demosaic + Simple 3A → `CMIOExtension` Virtual Camera (MVP)**
   - Run a lightweight **Adreno 650 Metal compute shader** (RAW10 → NV12 debayer + simple grey-world AWB + histogram AE updating sensor exposure/gain over CCI) in a userspace helper / **`CMIOExtension`** provider (signed & added to Owner TrustCache).
   - Register with 21H461's existing **`CoreMediaIO` / `mediaserverd` `CMIOExtensionProviderServer`** (`com.apple.cmio.registerassistantservice.system-extensions`).
   - Result: Standard iPadOS 17 apps supporting external cameras (FaceTime, Safari WebRTC, Photo Booth, third-party camera apps) immediately receive live NV12 `IOSurface` frames with **zero `H9ISP` reverse-engineering**.
4. **Camera C3 (Optional / Stretch) — Rear Wide AF + Stock Camera.app Integration**
   - Add `cam-sensor@0` + `actuator@0` (VCM contrast-detect AF) + `camera-flash@0` torch.
   - To make stock `Camera.app` see the camera (if it ignores `.external` CMIO devices), hook/shim at `CMCapture` / `H9ISP.mediacapture` boundary (userspace union-mount + TrustCache) rather than faking `AppleH9CamIn` in kernel.

---

## 5. Cross-Cutting Risks & Hard Dependencies

| Risk / Dependency | Impacted Subsystems | Concrete Mitigation |
|---|---|---|
| **Sandbox Grants (`NativeSandboxGrantProcess`)** | Video (`videocodecd`, `mediaplaybackd`, `mediaserverd`), Audio (`audiomxd`), Camera (`mediaserverd`) | `mediaserverd` uses Seatbelt profile `mediaserverd` (already sees `deny(1) iokit-open-user-client` on `AGXAccelerator`, noted in `package/Adreno650/PLAN.md:127`). Every custom IOService (`DaguAudio`, `AppleD5500`, `DaguCamera`, or `AppleVideoToolboxParavirtualizationDriver`) must either match an existing entitled UserClient class **or** set `NativeSandboxGrantProcess` listing exact process names. |
| **`mediaserverd` & `videocodecd` Jetsam / Corpse Unmap (`pmap_assert_free`)** | Video M2–M5, Camera | `mediaserverd` (`InactiveHard=75 MiB`) and `videocodecd` (`EnablePressuredExit=1`) get Jetsam-killed routinely. Never hand out `IOMallocContiguous` + `withPhysicalAddress` to userland (D-025); use `IOBufferMemoryDescriptor::inTaskWithOptions` with explicit lease counts and idempotent `clientDied → clientClose → free`. |
| **Owner TrustCache & `constraintCategory`** | Audio HAL (`DaguAudio.driver`), BT C-2 (`BlueTool`/`QcaBTType0`), Camera `CMIOExtension` | Any union-mounted userspace binary/bundle must have its CDHash registered in Owner TrustCache (`build-dagu-owner-trust.py`, default `category=0`, never overwrite Apple signatures on stock binaries). |
| **`IOSurface` Seed + Cache Coherency + Metal YCbCr Cap** | Video M4, Camera C2 | Venus/IFE DMA writes bypass CPU caches and `IOSurface` userspace lock → must execute `dc civac` (or uncached DMA mapping) **and** increment `IOSurface` seed on every frame (`OfflineMetalFrontend.mm:311`), respecting `MAX_IN_FLIGHT_YCBCR = 3` (`NativeMetalYCbCr.rs:20`). |
| **SMMU Stage-1 32-bit IOVA & Non-Secure SIDs Only** | Video (`0x2100`), Audio (`0x1801`), Camera (`0x800..0xc41`) | Never program TZ-owned secure SIDs (immediate bus/SMMU fault); keep Venus/Camera IOVAs inside 32-bit range (`< 4 GiB`) because XNU bank 1 RAM is at `0xc0000000..0x280000000` (6 GiB window). |
| **19.2 MHz vs 24 MHz Timebase Drift** | Audio (solved), Video/Camera A/V sync | Audio already patches CoreAudio's 24 MHz constant via `DAGU_AUDIO_SEL_SET_HOST_CLOCK`. Verify `CMClock` / `CMSampleBuffer` PTS timestamps in Video/Camera stay aligned with `mach_timebase_info` (19.2 MHz) so A/V sync does not drift 25%. |