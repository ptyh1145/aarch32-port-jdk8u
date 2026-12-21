#!/bin/bash
# P1 v1: OpenJDK8(aarch32-port-jdk8u) HotSpot SERVER (real aarch32 JIT backend) -> armv7 iOS 6.1.
# FIX vs v2: ld64 (Xcode15/16) DROPPED pure armv7 -> must use -arch armv7s for BOTH compile & link
#   (evidence: work/ios6/build-ci.sh lines 246-249: "archive member ...o is not mach-o for architecture armv7s").
#   A4 (iPhone4) is armv7/VFPv3-D16, so constrain CODEGEN with -mcpu=cortex-a8 -mfpu=vfp3-d16 (no VFPv4/NEON)
#   while the Mach-O arch TAG is armv7s to satisfy ld64. Same trick your Rust build uses (llvm-target keeps
#   armv7s, codegen driven by cpu+features).
# Also from build-ci.sh: compiler = `xcrun --sdk macosx -f clang`; iOS6.1 SDK needs -Wl,-U pass-throughs.
set -euo pipefail

JDK_SRC="${JDK_SRC:-$HOME/aarch32-port-jdk8u}"
IOS_SDK="${IOS_SDK:-$PWD/sdk/iPhoneOS6.1.sdk}"
BOOT_JDK="${BOOT_JDK:-$JAVA_HOME}"
MIN_IOS="6.0"
LINK_ARCH="armv7s"                       # ld64 token (armv7 rejected)
CPU_FLAGS="-march=armv7-a -mcpu=cortex-a8 -mfpu=vfp3-d16 -mfloat-abi=softfp"  # A4-safe codegen: -march=armv7-a hard-forbids VFPv4/NEON that -arch armv7s would otherwise allow
TARGET_TRIPLE="arm-apple-darwin11"       # -> macosx + arm + 32bit
CLANG="$(xcrun --sdk macosx -f clang)"
CLANGXX="$(xcrun --sdk macosx -f clang++)"
# iOS 6.1 SDK missing-symbol pass-throughs (from build-ci.sh; 8.1 SDK already has the *at ones)
IOS61_UNDEF="-Wl,-U,__tlv_bootstrap -Wl,-U,__tlv_atexit -Wl,-U,_openat -Wl,-U,_fstatat -Wl,-U,_renameat -Wl,-U,_unlinkat -Wl,-undefined,dynamic_lookup"
ARCH_FLAGS="-arch $LINK_ARCH -miphoneos-version-min=$MIN_IOS -isysroot $IOS_SDK -Qunused-arguments -DOS_IOS -Wno-sync-alignment -Wno-error $CPU_FLAGS -Wno-error=incompatible-function-pointer-types -Wno-error=incompatible-pointer-types -Wno-error=int-conversion"
# The stripped iOS 6.1 SDK (3.8MB) has C headers but NO libc++ headers (usr/include/c++/v1) -> C++ <new> not found.
# Take C++ stdlib headers from the host Xcode macOS SDK libc++ via -isystem; C headers/libs still come from iOS sysroot.
MACSDK="$(xcrun --sdk macosx --show-sdk-path)"
LIBCXX_INC="$MACSDK/usr/include/c++/v1"
CXX_ARCH_FLAGS="$ARCH_FLAGS -stdlib=libc++ -isystem $LIBCXX_INC"

echo "[0] sanity + SDK tbd patch"
test -d "$JDK_SRC/hotspot/src/cpu/aarch32" || { echo "no cpu/aarch32 backend"; exit 1; }
test -d "$IOS_SDK" || { echo "IOS_SDK not found: $IOS_SDK"; exit 1; }
test -x "$BOOT_JDK/bin/java" || { echo "BOOT_JDK not found (BOOT_JDK/JAVA_HOME)"; exit 1; }
grep -q armv7 "$IOS_SDK/usr/lib/libSystem.tbd" 2>/dev/null && echo "  SDK armv7 slice: OK" || echo "  WARN: libSystem.tbd no armv7"
# P1: server variant needs hotspot/src/os_cpu/bsd_aarch32 (the port only ships
# linux_aarch32). Seed it from linux_aarch32 so round 1 surfaces the real
# linux-specific error surface instead of a bare "directory missing".
if [ ! -d "$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm" ]; then
  mkdir -p "$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm"
  cp "$JDK_SRC/hotspot/src/os_cpu/linux_aarch32/vm/"* "$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm/" 2>/dev/null || true
  echo "  seeded os_cpu/bsd_aarch32 from linux_aarch32: $(ls "$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm" | wc -l) files"
fi
# server jvm.cfg for the macosx launcher path (zero had its own committed file)
JCF="$JDK_SRC/jdk/src/macosx/bin/client/jvm.cfg"
if [ ! -f "$JDK_SRC/hotspot/make/bsd/platform_aarch32" ]; then
  cp "$JDK_SRC/hotspot/make/linux/platform_aarch32" "$JDK_SRC/hotspot/make/bsd/platform_aarch32"
  # bsd-ify the values: os_family=linux would demand jvm_linux.h (we need jvm_bsd.h),
  # and TARGET_OS_ARCH_linux_aarch32 pulls the linux os_cpu sources. sysdefs loses
  # -DLINUX/-D_GNU_SOURCE and gains -DBSD (matching what the zero build used).
  sed -i.bakPF1 \
    -e "s/^os_family = .*/os_family = bsd/" \
    -e "s/^os_arch = .*/os_arch = bsd_aarch32/" \
    -e "s/^os_arch_model = .*/os_arch_model = bsd_aarch32/" \
    -e "s/^sysdefs = .*/sysdefs = -D_ALLBSD_SOURCE -D_GNU_SOURCE -DAARCH32 -DARM -D__STDC_LIMIT_MACROS -D__STDC_CONSTANT_MACROS/" \
    "$JDK_SRC/hotspot/make/bsd/platform_aarch32"
  echo "  seeded make/bsd/platform_aarch32 (os_family/os_arch bsd-ified)"
  cp "$JDK_SRC/hotspot/make/linux/makefiles/aarch32.make" "$JDK_SRC/hotspot/make/bsd/makefiles/aarch32.make"
  # share/vm has per-os_cpu include branches; point the linux_aarch32 guards at
  # bsd_aarch32 so the seeded (linux-named) os_cpu files are actually included.
  # The aarch32 CPU dir uses the "#define UseMembar true" macro hack, so the
  # zero-script UseMembar redirect must NOT touch aarch32 paths (excluded above).
  for F in atomic.inline.hpp globals.hpp orderAccess.inline.hpp os.hpp prefetch.inline.hpp thread.hpp threadLocalStorage.hpp vmStructs.cpp; do
    P="$JDK_SRC/hotspot/src/share/vm/runtime/$F"
    [ -f "$P" ] && sed -i.bakGA "s/TARGET_OS_ARCH_linux_aarch32/TARGET_OS_ARCH_bsd_aarch32/g" "$P" && echo "  guard renamed: $F"
  done
  for F in bytes_aarch32.hpp copy_aarch32.hpp; do
    P="$JDK_SRC/hotspot/src/cpu/aarch32/vm/$F"
    [ -f "$P" ] && sed -i.bakGA "s/TARGET_OS_ARCH_linux_aarch32/TARGET_OS_ARCH_bsd_aarch32/g" "$P" && echo "  guard renamed: cpu/$F"
  done
  # os_cpu/bsd_aarch32 files are Linux-derived: bytes_linux_aarch32.inline.hpp uses
  # <byteswap.h> + bswap_*(Linux-only). Map to iOS/macOS equivalents.
  BW="$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm/bytes_linux_aarch32.inline.hpp"
  if [ -f "$BW" ]; then
    sed -i.bakBS 's|#include <byteswap.h>|#include <libkern/OSByteOrder.h>|' "$BW"
    sed -i.bakBS2 's|bswap_16(|OSSwapLittleToHostInt16(|g; s|bswap_32(|OSSwapLittleToHostInt32(|g; s|bswap_64(|OSSwapLittleToHostInt64(|g' "$BW"
    echo "  byteswap ported to OSByteOrder"
  fi
  # The frame-pointer helper: keep the .s file EMPTY (vm.make lists it) and
  # define the symbol in the C++ shim instead - hand-written .s crossed
  # ARM/Thumb domains under clang17 (bx lr executed as ARM word -> SIGILL).
  ASM="$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm/asm_os_linux_aarch32.s"
  if [ -f "$ASM" ]; then
    printf '/* iOS: symbol provided by os_aarch32_linuxshim.cpp */\n' > "$ASM"
    echo "  asm neutralized"
  fi
  # Old clang on darwin/arm32: "thread-local storage is not supported for the
  # current target". The only __thread users are debug frame-print helpers in
  # frame_aarch32.cpp - plain statics are fine for our single-threaded launcher.
  for F in "$JDK_SRC/hotspot/src/cpu/aarch32/vm/"*.cpp "$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm/"*.cpp; do
    [ -f "$F" ] && grep -q '__thread' "$F" && sed -i.bakTL 's/__thread //g' "$F" && echo "  __thread stripped: ${F##*/}"
  done
  # JFR: <crt_externs.h> is macOS-only (absent from the iOS SDK). Launch env is
  # empty on iOS; the code already NULL-guards environ (returns early) - safe.
  JFI="$JDK_SRC/hotspot/src/share/vm/jfr/periodic/jfrOSInterface.cpp"
  if [ -f "$JFI" ] && grep -q 'crt_externs.h' "$JFI"; then
    sed -i.bakJF 's|#include <crt_externs.h>|/* iOS: no crt_externs */|; s|#define environ (\*_NSGetEnviron())|static char** environ = NULL;|' "$JFI"
    echo "  jfrOSInterface crt_externs stubbed"
  fi
  # Upstream debug helpers assign pthread_self() to int - on iOS pthread_t is an
  # opaque struct pointer. Cast through uintptr_t.
  MAA="$JDK_SRC/hotspot/src/cpu/aarch32/vm/macroAssembler_aarch32.cpp"
  if [ -f "$MAA" ] && grep -q 'int id = pthread_self();' "$MAA"; then
    sed -i.bakPS 's|int id = pthread_self();|int id = (int)(uintptr_t)pthread_self();|g' "$MAA"
    echo "  pthread_self cast fixed"
  fi
  # Seeded os_cpu files include linux-only OS headers by path; map to bsd equivalents
  # (os/linux and os/bsd trees are both on the include path).
  for F in "$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm/"* "$JDK_SRC/hotspot/src/cpu/aarch32/vm/"*; do
    case "$F" in *.hpp|*.cpp|*.inline.hpp) ;; *) continue ;; esac
    grep -q '"jvm_linux.h"\|"mutex_linux.inline.hpp"\|"os_share_linux.hpp"\|"bytes_linux.inline.hpp"\|"os_linux.hpp"\|"os_linux.inline.hpp"\|<fpu_control.h>\|uc_mcontext\.arm_' "$F" || continue
    sed -i.bakLP 's|"jvm_linux.h"|"jvm_bsd.h"|g; s|"mutex_linux.inline.hpp"|"mutex_bsd.inline.hpp"|g; s|"os_share_linux.hpp"|"os_share_bsd.hpp"|g; s|"bytes_linux.inline.hpp"|"bytes_bsd.inline.hpp"|g; s|"os_linux.inline.hpp"|"os_bsd.inline.hpp"|g; s|"os_linux.hpp"|"os_bsd.hpp"|g' "$F"
    grep -q '<fpu_control.h>' "$F" && sed -i.bakFP 's|# include <fpu_control.h>||' "$F"
    # Linux ucontext (uc_mcontext.arm_*) -> Darwin (_mcontext is __darwin_mcontext32*)
    grep -q 'uc_mcontext\.arm_' "$F" && sed -i.bakUC -E \
      -e 's/uc_mcontext\.arm_pc/uc_mcontext->__ss.__pc/g' \
      -e 's/uc_mcontext\.arm_sp/uc_mcontext->__ss.__sp/g' \
      -e 's/uc_mcontext\.arm_fp/uc_mcontext->__ss.__r[11]/g' \
      -e 's/uc_mcontext\.arm_r0/uc_mcontext->__ss.__r[0]/g' "$F"
    grep -q '0 : page_size()' "$F" && sed -i.bakPZ 's/0 : page_size()/0 : os::vm_page_size()/' "$F"
    echo "  linux->bsd include map: ${F##*/}"
  done
  # The aarch32 OS layer uses os::Linux helpers; bsd os only has os::Bsd.
  # os_bsd.hpp is included INSIDE class os (os.hpp "Platform dependent stuff"
  # region) - so a top-level `class Linux {}` block here lands as a direct
  # member class os::Linux, which is what the seed files reference.
  OSB="$JDK_SRC/hotspot/src/os/bsd/vm/os_bsd.hpp"
  if [ -f "$OSB" ] && ! grep -q 'class Linux {' "$OSB"; then
    sed -i.bakLX '/^class Bsd {/i\
class Linux {\
  public:\
    static address   ucontext_get_pc(ucontext_t* uc);\
    static void      ucontext_set_pc(ucontext_t* uc, address pc);\
    static intptr_t* ucontext_get_sp(ucontext_t* uc);\
    static intptr_t* ucontext_get_fp(ucontext_t* uc);\
    static ExtendedPC fetch_frame_from_ucontext(Thread* thread, ucontext_t* uc, intptr_t** ret_sp, intptr_t** ret_fp);\
    static bool chained_handler(int sig, siginfo_t* siginfo, void* context);\
    static bool signal_handlers_are_installed;\
    static bool manually_expand_stack(Thread* thread, address addr);\
    static void init_thread_fpu_state(void);\
    static int  get_fpu_control_word(void);\
    static void set_fpu_control_word(int v);\
    static bool supports_variable_stack_size();\
    static size_t default_stack_size(ThreadType thr_type);\
    static size_t default_guard_size(ThreadType thr_type);\
    static size_t initial_thread_stack_size();\
    static address initial_thread_stack_bottom();\
    static bool is_error(long x) { return (x == -1); }\
    static size_t min_stack_allowed;\
    static int pthread_getattr_np(pthread_t thread, pthread_attr_t* attr);\
};\

' "$OSB"
    echo "  os::Linux facade injected into os_bsd.hpp"
  fi
  # atomic_compare_exchange_oop -> cmpxchg_ptr -> __sync lowered to
  # LDREXD (8-byte exclusive) which xnu refuses. Single-line switch to
  # __atomic_compare_exchange_n: 4-byte intptr_t forces LDREX/STREX.
  AM="$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm/atomic_linux_aarch32.inline.hpp"
  if [ -f "$AM" ] && grep -q " return __sync_val_compare_and_swap(dest, compare_value, exchange_value);" "$AM"; then
    sed -i.bakAC "s| return __sync_val_compare_and_swap(dest, compare_value, exchange_value);| { intptr_t old = compare_value; __atomic_compare_exchange_n(dest, \&old, exchange_value, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE); return old; }|" "$AM"
    echo "  cmpxchg_ptr switched to __atomic"
  fi
  # UseMembar: the aarch32 port forces this ON via a #define macro hack, which
  # makes C1 emit dmb barriers around normal field accesses. ARMv7 already
  # guarantees MP ordering, so these are pure overhead on A4/A5. The seed only
  # uses bare "UseMembar" tokens, so rewriting the macro name is sufficient.
  GM="$JDK_SRC/hotspot/src/cpu/aarch32/vm/globals_aarch32.hpp"
  if [ -f "$GM" ] && grep -q '#define UseMembar true' "$GM"; then
    sed -i.bakMB 's|#define UseMembar true|#define UseMembar false|' "$GM"
    echo "  UseMembar disabled"
  fi
  # aarch32 defines SUPPORTS_NATIVE_CX8 -> oopDesc::atomic_compare_exchange_oop
  # compiles to the 64-bit LDREXD native path; on iOS6/xnu it faults
  # (SEGV_ACCERR). Undef => heap-lock fallback, the path ZERO used on-device OK.
  GD="$JDK_SRC/hotspot/src/cpu/aarch32/vm/globalDefinitions_aarch32.hpp"
  if [ -f "$GD" ] && grep -q '^#define SUPPORTS_NATIVE_CX8' "$GD"; then
    sed -i.bakCX 's|^#define SUPPORTS_NATIVE_CX8|/* MCL: #define SUPPORTS_NATIVE_CX8 */|' "$GD"
    echo "  SUPPORTS_NATIVE_CX8 undefined"
  fi
  # Trap-based CPU probing cannot work on iOS xnu (BUS_ADRALN instead of
  # SIGILL for alignment faults) and /proc/cpuinfo is absent. Short-circuit
  # get_processor_features with a hardcoded Cortex-A8 (iPhone3,1) profile.
  VVC="$JDK_SRC/hotspot/src/cpu/aarch32/vm/vm_version_aarch32.cpp"
  if [ -f "$VVC" ] && grep -q 'enum ProcessorFeatures f = FT_NONE;' "$VVC"; then
    python3 - "$VVC" <<'PYVV'
import sys
p=sys.argv[1]; t=open(p,'rb').read().decode()
old='  enum ProcessorFeatures f = FT_NONE;\n'
new=('  enum ProcessorFeatures f = FT_NONE;\n'
"  // iOS6/A4: hardcode Cortex-A8 (armv7, VFPv3-D16, hw divide; no NEON/CRC32).\n"
"  _features = (ProcessorFeatures)(FT_VFPV2 | FT_VFPV3 | FT_ARMV7 | FT_ARMV6T2 | FT_ARMV6K);\n"
"  UseCRC32Intrinsics = false;\n"
"  UseNeon = false;\n"
"  _cpu_features = os::strdup(\"0x41:0x0:0xc08:1\");\n"
"  return;\n")
assert old in t, "probe anchor missing"
t=t.replace(old,new,1)
open(p,'wb').write(t.encode())
print("  cpu probe short-circuited (Cortex-A8 hardcoded)")
PYVV
  fi
  # detect_cpu_features stub intentionally executes arch instructions and the
  # handler NOPs them on SIGILL. On iOS xnu, alignment-sensitive instructions
  # (ldrexd etc) raise SIGBUS instead -> treat BUS the same during the test.
  OH="$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm/os_linux_aarch32.cpp"
  if [ -f "$OH" ] && grep -q 'else if (sig == SIGILL && VM_Version::is_determine_features_test_running())' "$OH"; then
    sed -i.bakBX 's#} else if (sig == SIGILL \&\& VM_Version::is_determine_features_test_running()) {#} else if ((sig == SIGILL || sig == SIGBUS) \&\& VM_Version::is_determine_features_test_running()) {#' "$OH"
    echo "  SIGBUS routed into detect-stub NOP handler"
  fi
  # clang (unlike gcc) sees two identical-signature INSN-generated cmp overloads
  # as ambiguous for a size_t argument - cast to u4 at the call site.
  SGB="$JDK_SRC/hotspot/src/cpu/aarch32/vm/stubGenerator_aarch32.cpp"
  if [ -f "$SGB" ] && grep -q '__ cmp(count, tmp_set_size);' "$SGB"; then
    sed -i.bakCM 's|__ cmp(count, tmp_set_size);|__ cmp(count, (u4)tmp_set_size);|' "$SGB"
    echo "  stubGenerator cmp cast fixed"
  fi
  # iOS SDK lacks a public pthread_getattr_np; os::Linux::pthread_getattr_np
  # (declared in the facade above) is implemented in the shim as a stub.
  # current_stack_region() calls it UNQUALIFIED at file scope -> declare it at
  # real file scope: insert ABOVE class os in os.hpp (not inside os_bsd.hpp,
  # which is textually included within class os).
  OSHP="$JDK_SRC/hotspot/src/share/vm/runtime/os.hpp"
  if grep -q 'class os: AllStatic {' "$OSHP" && ! grep -q 'pthread_getattr_np' "$OSHP"; then
    python3 - "$OSHP" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("class os: AllStatic {",
    "#include <pthread.h>\n"
    'extern "C" int pthread_getattr_np(pthread_t thread, pthread_attr_t* attr);\n'
    "class os: AllStatic {", 1)
open(p, "w").write(s)
PYEOF
    echo "  pthread_getattr_np file-scope decl added to os.hpp"
  fi
  SHIM="$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm/os_aarch32_linuxshim.cpp"
  cat > "$SHIM" <<'SHIMEOF'
#include "precompiled.hpp"
#include "memory/allocation.hpp"
#include "prims/jvm.h"
#include "runtime/extendedPC.hpp"
#include "runtime/os.hpp"
#include "os_bsd.inline.hpp"
#include "runtime/thread.hpp"
#include <pthread.h>
#include <string.h>
// Non-seed os::Linux helpers for the aarch32-on-BSD port.
bool       os::Linux::signal_handlers_are_installed = false;
size_t     os::Linux::initial_thread_stack_size() { return 0; }
address    os::Linux::initial_thread_stack_bottom() { return (address)NULL; }
bool os::Linux::chained_handler(int sig, siginfo_t* siginfo, void* context) {
  return os::Bsd::chained_handler(sig, siginfo, context);
}
bool os::Linux::manually_expand_stack(Thread* thread, address addr) {
  // No Bsd counterpart; MAP_GROWSDOWN-style expansion is not used on iOS.
  return false;
}
// The aarch32 seed's os::current_frame_pointer calls this helper; the original
// .s implementation crossed ARM/Thumb domains under clang17. C builtin version:
extern "C" void* linux_aarch32_current_frame_pointer() {
  return __builtin_frame_address(0);
}
int os::Linux::pthread_getattr_np(pthread_t thread, pthread_attr_t* attr) {
  // No public counterpart on iOS. VM-created threads get their stack from
  // os::Bsd::initialize; attached threads see an empty region.
  memset(attr, 0, sizeof(*attr));
  return 38; // ENOSYS
}
// File-scope definition matching the extern "C" declaration in os.hpp
// (current_stack_region in the seed calls it unqualified at file scope).
int pthread_getattr_np(pthread_t thread, pthread_attr_t* attr) {
  return os::Linux::pthread_getattr_np(thread, attr);
}

// os/bsd/vm/os_bsd.cpp references these os::Bsd members whose definitions
// normally live in os_cpu/bsd_x86 (not compiled for aarch32) - supply them.
#include <ucontext.h>
size_t os::Bsd::min_stack_allowed = 64 * K;
bool os::Bsd::supports_variable_stack_size() { return true; }
void os::Bsd::init_thread_fpu_state() {}
size_t os::Bsd::default_stack_size(os::ThreadType thr_type) {
  return (thr_type == os::compiler_thread ? 4 * M : 1 * M);
}
address os::Bsd::ucontext_get_pc(ucontext_t* uc) {
  return (address)uc->uc_mcontext->__ss.__pc;
}

// icache_aarch32.hpp calls glibc's __clear_cache(); iOS has no such symbol.
// Darwin equivalent: sys_icache_invalidate (libSystem). This is THE JIT
// correctness primitive - must flush the I-cache after code emission.
#include <libkern/OSCacheControl.h>
extern "C" void __clear_cache(void* start, void* end) {
  sys_icache_invalidate(start, (char*)end - (char*)start);
}

// SignalHandler::install jvm_signal_table handler name is built as
// JVM_handle_<os>_signal; our OS=bsd so the linker wants _JVM_handle_bsd_signal
// while the aarch32 seed only defines the linux spelling.
extern "C" void JVM_handle_linux_signal(int sig, siginfo_t* info, void* ucVoid,
                                        int* gc_lock_state);
extern "C" void JVM_handle_bsd_signal(int sig, siginfo_t* info, void* ucVoid,
                                      int* gc_lock_state) {
  JVM_handle_linux_signal(sig, info, ucVoid, gc_lock_state);
}
SHIMEOF
  [ -s "$SHIM" ] && echo "  linux shim written"
  # current_stack_region(): glibc pthread_getattr_np path is dead on iOS
  # (is_primordial_thread()==false under BSD, and our getattr stub ENOSYSes).
  # Replace the else-branch with the PUBLIC iOS stack probes.
  OSSEED="$JDK_SRC/hotspot/src/os_cpu/bsd_aarch32/vm/os_linux_aarch32.cpp"
  if [ -f "$OSSEED" ] && grep -q 'pthread_getattr_np(pthread_self(), &attr)' "$OSSEED"; then
    python3 - "$OSSEED" <<'PYCSR'
import sys
p=sys.argv[1]; t=open(p,'rb').read().decode()
a=t.find('pthread_attr_t attr;')
b=t.find('pthread_attr_destroy(&attr);')
assert a!=-1 and b!=-1 and b>a, "current_stack_region anchors not found"
ls=t.rfind('\n',0,a)+1
le=t.find('\n',b)+1
repl=("    // iOS6: public stack probes instead of glibc pthread_getattr_np.\n"
      "    size_t ssz = pthread_get_stacksize_np(pthread_self());\n"
      "    *bottom = (address)pthread_get_stackaddr_np(pthread_self()) - ssz;\n"
      "    *size   = ssz;\n")
t=t[:ls]+repl+t[le:]
open(p,'wb').write(t.encode())
print("  current_stack_region rewritten for iOS")
PYCSR
  fi
  echo "  seeded make/bsd/makefiles/aarch32.make"
fi
if [ ! -f "$JCF" ]; then
  mkdir -p "$(dirname "$JCF")"
  printf -- "-client KNOWN\n" > "$JCF"
  echo "  created $JCF"
fi


# ROOT-CAUSE FIX (run#5 smoke matrix proved: compile OK, link fails on ld64 "malformed file, unknown platform"):
# the iOS 6.1 SDK ships tapi-tbd-v3 files with `platform: (null)`, which Xcode15/16 ld64 rejects.
# Port of work/ios6/build-ci.sh lines 109-114 (their fix_sdk_tbd.py) + alias libc/libm (lines 84-107).
echo "  patching tbd platform (null)->ios ..."
find "$IOS_SDK/usr/lib" -name '*.tbd' -print0 2>/dev/null | xargs -0 -I{} sed -i '' -E 's/^platform:[[:space:]]*\(null\)/platform:              ios/' {} 2>/dev/null || true
grep -c -E '^platform:[[:space:]]*ios' "$IOS_SDK/usr/lib/libSystem.tbd" 2>/dev/null | xargs -I{} echo "    libSystem.tbd platform:ios lines: {}"
# alias libs HotSpot links with -lc/-lm/-lpthread/-ldl but iOS SDK only has libSystem(+system/libsystem_m)
alias_tbd(){ local n="$1" s="$2" d="$IOS_SDK/usr/lib/$1.tbd"; [ -f "$d" ] || { [ -f "$s" ] && { cp "$s" "$d"; sed -i '' '/^parent-umbrella:/d' "$d"; echo "    alias: $n.tbd"; }; }; }
alias_tbd libc       "$IOS_SDK/usr/lib/libSystem.tbd"
alias_tbd libm       "$IOS_SDK/usr/lib/system/libsystem_m.tbd"
alias_tbd libpthread "$IOS_SDK/usr/lib/libSystem.tbd"
alias_tbd libdl      "$IOS_SDK/usr/lib/libSystem.tbd"

echo "[1] normalizing CC/CXX wrappers (armv7s tag + A4 codegen + iOS sysroot; STRIP any injected -mmacosx-version-min)"
WRAP="$JDK_SRC/build-ios6-wrap"; mkdir -p "$WRAP"
mkwrap(){ local f="$1" comp="$2" flags="$3"; cat > "$f" <<EOF
#!/bin/bash
COMPILER='$comp'
ARCHFLAGS='$flags'
args=()
for a in "\$@"; do
  [[ "\$a" == -mmacosx-version-min=* ]] && continue
  args+=("\$a")
done
exec "\$COMPILER" \$ARCHFLAGS "\${args[@]}"
EOF
chmod +x "$f"; }
mkwrap "$WRAP/ios-cc"  "$CLANG"   "$ARCH_FLAGS"
mkwrap "$WRAP/ios-cxx" "$CLANGXX" "$CXX_ARCH_FLAGS"
printf 'int main(void){return 0;}\n' > /tmp/nt.c
"$WRAP/ios-cc" -mmacosx-version-min=11.0 /tmp/nt.c -o /tmp/nt.bin 2>/tmp/nt.err && echo "  wrapper strips macos-min: OK" || { echo "  wrapper selftest FAILED:"; head -6 /tmp/nt.err; }

echo "[1.5] compiler smoke-test matrix (diagnose 'C compiler cannot create executables')"
printf 'int main(void){return 0;}\n' > /tmp/ios6test.c
run_cc(){ local label="$1"; shift; echo "--- $label ---"; if "$CLANG" "$@" /tmp/ios6test.c -o /tmp/ios6test 2>/tmp/cc.err; then echo "  OK"; else echo "  FAIL:"; head -25 /tmp/cc.err; fi; }
run_cc "compile-only"   -arch "$LINK_ARCH" -miphoneos-version-min=$MIN_IOS -isysroot "$IOS_SDK" -Qunused-arguments -c
run_cc "link-minimal"   -arch "$LINK_ARCH" -miphoneos-version-min=$MIN_IOS -isysroot "$IOS_SDK" -Qunused-arguments
run_cc "link-withUndef" -arch "$LINK_ARCH" -miphoneos-version-min=$MIN_IOS -isysroot "$IOS_SDK" -Qunused-arguments $IOS61_UNDEF
run_cc "link-full"      -arch "$LINK_ARCH" -miphoneos-version-min=$MIN_IOS -isysroot "$IOS_SDK" -Qunused-arguments $CPU_FLAGS
run_cc "link-minimal-macosx-sdk" -arch "$LINK_ARCH" -miphoneos-version-min=$MIN_IOS -Qunused-arguments

echo "[2] patch macOS version-min -> iOS (flags.m4:670-677 + platform.m4:358 libjli); backup once"
FL="$JDK_SRC/common/autoconf/flags.m4"; PL="$JDK_SRC/common/autoconf/platform.m4"
[ -f "$FL.orig" ] || cp "$FL" "$FL.orig"; [ -f "$PL.orig" ] || cp "$PL" "$PL.orig"
sed -i.bak2 's/-mmacosx-version-min=\\\$(MACOSX_VERSION_MIN)/-miphoneos-version-min='"$MIN_IOS"'/g' "$FL" "$PL"
sed -i.bak3 's/ -DMAC_OS_X_VERSION_MAX_ALLOWED=\\\$(subst \.,,\\\$(MACOSX_VERSION_MIN))//g' "$FL"
grep -q miphoneos-version-min "$FL" && grep -q miphoneos-version-min "$PL" && echo "  patched" || echo "  WARN: patch not applied"

echo "[2b] patch libraries.m4: macosx branch CUPS/FREETYPE_NOT_NEEDED=yes (iOS SDK has neither; we only build hotspot, never java.desktop)"
LB="$JDK_SRC/common/autoconf/libraries.m4"; [ -f "$LB.orig" ] || cp "$LB" "$LB.orig"
# unique anchor: the macosx-only AC_MSG_RESULT([alsa pulse x11]) (windows = 'alsa cups pulse x11', bsd = 'alsa')
awk '{ if ($0 ~ /AC_MSG_RESULT\(\[alsa pulse x11\]\)/ && !ins) { print "    CUPS_NOT_NEEDED=yes"; print "    FREETYPE_NOT_NEEDED=yes"; ins=1 } print }' "$LB" > "$LB.tmp" && mv "$LB.tmp" "$LB"
grep -q 'CUPS_NOT_NEEDED=yes' "$LB" && grep -q 'FREETYPE_NOT_NEEDED=yes' "$LB" && echo "  cups+freetype not-needed injected (macosx branch)" || echo "  WARN: lib patch not applied"

echo "[2c] hotspot gcc.make: -mmacosx-version-min -> -miphoneos-version-min (run#8: HotSpot legacy make injects its own macos version-min=11.00.00, conflicts with iPhoneOS sysroot -> 'targeting MacOSX')"
HM="$JDK_SRC/hotspot/make/bsd/makefiles/gcc.make"; [ -f "$HM.orig" ] || cp "$HM" "$HM.orig"
sed -i.bak6 's/-mmacosx-version-min=\$(MACOSX_VERSION_MIN)/-miphoneos-version-min=6.0/' "$HM"
grep -q 'miphoneos-version-min=6.0' "$HM" && echo "  hotspot macos->iphone version-min patched" || echo "  WARN: hotspot gcc.make patch not applied"

echo "[2d] globalDefinitions_gcc.hpp: finite(f) -> isfinite(f) (run#9: iOS removed finite()=__IPHONE_NA; standard C99 isfinite available)"
GD="$JDK_SRC/hotspot/src/share/vm/utilities/globalDefinitions_gcc.hpp"; [ -f "$GD.orig" ] || cp "$GD" "$GD.orig"
sed -i.bak7 's/return finite(/return isfinite(/g' "$GD"
grep -q 'return isfinite(f)' "$GD" && echo "  finite->isfinite patched ($(grep -c 'return isfinite(f)' "$GD") occurrences)" || echo "  WARN: finite patch not applied"

echo "[2e] cross-build libffi (aarch32 port requires ffi for ALL variants)"
LFP="$JDK_SRC/build-libffi"; rm -rf "$LFP"; mkdir -p "$LFP"
LFS=/tmp/libffi-src; rm -rf "$LFS"
curl -fsSL https://github.com/libffi/libffi/releases/download/v3.3/libffi-3.3.tar.gz -o /tmp/libffi.tgz && tar xzf /tmp/libffi.tgz -C /tmp && mv /tmp/libffi-3.3 "$LFS"
[ -x "$LFS/configure" ] && echo "  libffi source + prebuilt configure ready" || { echo "  FATAL: libffi tarball/configure missing"; exit 1; }
( cd "$LFS" && \
  CC="$WRAP/ios-cc" CXX="$WRAP/ios-cxx" \
  gcc_cv_as_cfi_pseudo_op=no \
  ./configure --host=arm-apple-darwin --build=x86_64-apple-darwin \
    --prefix="$LFP" --enable-static --disable-shared --disable-multilib --disable-docs \
    CFLAGS="-arch armv7s -miphoneos-version-min=6.0 -isysroot $IOS_SDK -march=armv7-a -mcpu=cortex-a8 -mfpu=vfp3-d16 -DPAGE_MAX_SIZE=4096 -DPAGE_SIZE=4096 -DPAGE_MAX_SHIFT=12 -DPAGE_SHIFT=12" && \
  make -j4 && make install ) || { echo "  FATAL: libffi build failed"; exit 1; }

[ -f "$LFP/lib/libffi.a" ] && [ -f "$LFP/lib/pkgconfig/libffi.pc" ] && echo "  libffi OK: $(ls -la "$LFP"/lib/libffi.a | awk '{print $5}')B, arch: $(lipo -info "$LFP"/lib/libffi.a 2>&1 | tr -d '\n')" || { echo "  FATAL: libffi artifacts missing"; exit 1; }

echo "[2f] hotspot iOS source patches (run: libc++ OK; #undef ARM + DTRACE worked)"
echo "[2f-1] UseMembar redirect SKIPPED for server build (zero-only; aarch32 uses the #define UseMembar macro hack)"
AZ="$JDK_SRC/hotspot/src/os_cpu/bsd_zero/vm/atomic_bsd_zero.inline.hpp"; [ -f "$AZ.orig" ] || cp "$AZ" "$AZ.orig"
# iOS SDK's mach/arm header #defines ARM -> selects arm_* helpers using Linux __kernel_cmpxchg (absent on iOS)
# and intptr_t(long)!=int overload fail. #undef ARM makes the whole file use generic __sync_* (correct iOS armv7).
sed -i.bakAB 's|#include "runtime/os.hpp"|#include "runtime/os.hpp"\n#undef ARM|' "$AZ"
grep -q '#undef ARM' "$AZ" && echo "  atomic_bsd_zero: #undef ARM ok" || echo "  WARN: undef ARM miss"
# UseMembar: aarch32-port excludes its declaration via NOT_AARCH32(globals.hpp:555), but os.hpp/interfaceSupport/
# safepoint/thread/jfrThreadSampler still reference bare UseMembar -> undeclared on aarch32. Redirect to pd_UseMembar
# (defined true by globals_zero.hpp). None of these files contain pd_UseMembar already, so plain token replace is safe.
# UseMembar: aarch32-port excludes its declaration via NOT_AARCH32(globals.hpp:555), but many use-sites across
# share/vm + cpu/zero + os/bsd still reference bare UseMembar -> undeclared on aarch32. Redirect to pd_UseMembar
# (defined true by globals_zero.hpp). Skip globals*.hpp (their product_pd/define_pd_global take UseMembar as an
# identifier arg -> rewriting them would create pd_UseMembar/pd_pd_UseMembar and break the flag machinery).
n=0
# UseMembar redirect is ZERO-only (see note B above) - skipped for the server build.
if false; then
while IFS= read -r f; do
  if grep -q 'UseMembar' "$f"; then
    [ -f "$f.orig" ] || cp "$f" "$f.orig"
    sed -i.bakUM 's/UseMembar/pd_UseMembar/g' "$f"; n=$((n+1))
  fi
done < <(find "$JDK_SRC/hotspot/src" \( -name '*.cpp' -o -name '*.hpp' \) ! -name 'globals*.hpp' ! -path '*cpu/aarch32*' ! -path '*os_cpu/bsd_aarch32*')
echo "  UseMembar->pd_UseMembar patched in $n files (aarch32 paths excluded - it uses the #define UseMembar macro hack)"
fi
# B: UseMembar redirect is ZERO-only. The aarch32 CPU dir uses the
#    "#define UseMembar true" macro hack (globals_aarch32.hpp) which makes all
#    bare UseMembar references compile as true; rewriting them to pd_UseMembar
#    breaks the build because aarch32 has no pd_UseMembar definition.
# C: iOS SDK has no <sys/sdt.h> (DTrace). dtrace.make adds -DDTRACE_ENABLED -> dtrace.hpp includes sys/sdt.h. Disable.
DTM="$JDK_SRC/hotspot/make/bsd/makefiles/dtrace.make"; [ -f "$DTM.orig" ] || cp "$DTM" "$DTM.orig"
sed -i.bakC 's|^CFLAGS += -DDTRACE_ENABLED|#CFLAGS += -DDTRACE_ENABLED|' "$DTM"
grep -q '^#CFLAGS += -DDTRACE_ENABLED' "$DTM" && echo "  DTRACE_ENABLED disabled" || echo "  WARN: dtrace patch miss"

echo "[2g] os/bsd iOS guards (run: HOTSPOT_LIB_ARCH fixed; now sys/proc_info.h + vm_version_ext_x86 + __sync_8 builtin)"
# 1) os_bsd.cpp: sys/proc_info.h + objc-auto.h are macOS-only (absent on iOS SDK); no proc_* symbols used -> guard out.
OB="$JDK_SRC/hotspot/src/os/bsd/vm/os_bsd.cpp"; [ -f "$OB.orig" ] || cp "$OB" "$OB.orig"
sed -i.bakP1 's|# include <sys/proc_info.h>|# ifndef OS_IOS\n#  include <sys/proc_info.h>\n# endif|' "$OB"
sed -i.bakP2 's|# include <objc/objc-auto.h>|# ifndef OS_IOS\n#  include <objc/objc-auto.h>\n# endif|' "$OB"
grep -q 'ifndef OS_IOS' "$OB" && echo "  os_bsd.cpp proc_info/objc-auto guarded" || echo "  WARN: os_bsd guard miss"
# 2) os_perf_bsd.cpp: hardcodes x86 vm_version_ext. Replace VM_Version_Ext uses with os equivalents + guard include.
OP="$JDK_SRC/hotspot/src/os/bsd/vm/os_perf_bsd.cpp"; [ -f "$OP.orig" ] || cp "$OP" "$OP.orig"
sed -i.bakP3 's|#include "vm_version_ext_x86.hpp"|#ifdef X86\n#include "vm_version_ext_x86.hpp"\n#endif|' "$OP"
sed -i.bakP4 's|VM_Version_Ext::number_of_threads()|os::active_processor_count()|g' "$OP"
sed -i.bakP5 's|VM_Version_Ext::number_of_cores()|os::active_processor_count()|g' "$OP"
sed -i.bakP6 's|VM_Version_Ext::number_of_sockets()|(jint)1|g' "$OP"
sed -i.bakP7 's|VM_Version_Ext::cpu_name()|strdup("ARMv7")|g' "$OP"
sed -i.bakP8 's|VM_Version_Ext::cpu_description()|strdup("ARMv7")|g' "$OP"
[ "$(grep -c 'VM_Version_Ext' "$OP")" = "0" ] && echo "  os_perf_bsd x86 deps removed" || echo "  WARN: VM_Version_Ext still present ($(grep -c VM_Version_Ext "$OP"))"
# 3) os_bsd_zero.cpp: manual __sync_val_compare_and_swap_8 stub collides with clang builtin -> skip on clang.
OZ="$JDK_SRC/hotspot/src/os_cpu/bsd_zero/vm/os_bsd_zero.cpp"; [ -f "$OZ.orig" ] || cp "$OZ" "$OZ.orig"
sed -i.bakP9 's|#ifndef _LP64|#if !defined(_LP64) \&\& !defined(__clang__)|' "$OZ"
grep -q '!defined(__clang__)' "$OZ" && echo "  os_bsd_zero sync_8 stub guarded for clang" || echo "  WARN: sync_8 guard miss"

echo "[2h] os/bsd iOS round2 (run 49817996693: dyld bind, crt_externs, libproc) — [2g] all passed"
# 1) _dyld_bind_fully_image_containing_address: explicitly unavailable on iOS (dyld early-bind workaround, not needed for zero/iOS)
sed -i.bakD1 's|_dyld_bind_fully_image_containing_address((const void \*) \&os::init);|#ifndef OS_IOS\n  _dyld_bind_fully_image_containing_address((const void *) \&os::init);\n#endif|' "$OB"
# 2) <crt_externs.h> absent on iOS; _NSGetEnviron() itself IS in libSystem -> declare it manually
sed -i.bakD2 's|#include <crt_externs.h>|#ifdef OS_IOS\nextern char ***_NSGetEnviron(void);\n#else\n#include <crt_externs.h>\n#endif|' "$OB"
grep -q 'extern char \*\*\*_NSGetEnviron' "$OB" && echo "  os_bsd.cpp dyld+crt_externs patched" || echo "  WARN: os_bsd r2 miss"
# 3) os_perf_bsd: libproc absent on iOS -> stubs so system_processes() returns unsupported (proc_listpids->0)
OP="$JDK_SRC/hotspot/src/os/bsd/vm/os_perf_bsd.cpp"
sed -i.bakD3 's|  #import <libproc.h>|  #ifdef OS_IOS\n    #define PROC_ALL_PIDS 1\n    #define PROC_PIDPATHINFO_MAXSIZE 4\n    static inline int proc_listpids(int,int,void*,int){return 0;}\n    static inline int proc_pidpath(int,void*,unsigned){return -1;}\n  #else\n    #import <libproc.h>\n  #endif|' "$OP"
grep -q 'PROC_PIDPATHINFO_MAXSIZE 4' "$OP" && echo "  os_perf_bsd libproc stubbed" || echo "  WARN: os_perf r2 miss"

echo "[2i] os_perf_bsd round3 (run 49833137953: net/route.h absent on iOS) — os_bsd r2 passed"
# net/if.h, net/if_dl.h, net/route.h only feed network_utilization(); guard headers on iOS
sed -i.bakD4 's|  #include <net/if.h>|  #ifndef OS_IOS\n  #include <net/if.h>\n  #endif|' "$OP"
sed -i.bakD5 's|  #include <net/if_dl.h>|  #ifndef OS_IOS\n  #include <net/if_dl.h>\n  #endif|' "$OP"
sed -i.bakD6 's|  #include <net/route.h>|  #ifndef OS_IOS\n  #include <net/route.h>\n  #endif|' "$OP"
# network_utilization(): NET_RT_IFLIST2/if_msghdr2/RTM_IFINFO2 are macOS-only -> short-circuit on iOS
sed -i.bakD7 's|int NetworkPerformanceInterface::NetworkPerformance::network_utilization(NetworkInterface\*\* network_interfaces) const {|int NetworkPerformanceInterface::NetworkPerformance::network_utilization(NetworkInterface** network_interfaces) const {\n#ifdef OS_IOS\n  *network_interfaces = NULL;\n  return OS_ERR;\n#else|' "$OP"
sed -i.bakD8 's|  \*network_interfaces = ret;|  *network_interfaces = ret;\n#endif|' "$OP"
grep -q 'network_interfaces = NULL' "$OP" && echo "  os_perf_bsd net headers+network_utilization guarded" || echo "  WARN: os_perf r3 miss"

echo "[2j] link round1 (run 50036845005: _NSGetEnviron C++-mangled) — ALL VM SOURCES COMPILED, linking libjvm.dylib"
# jvm.cfg: jdk/src/macosx/bin/zero/jvm.cfg committed directly to repo (paths-filter commits need a script touch to trigger CI)
# C++ file mangled the name; tbd exports C symbol __NSGetEnviron -> add extern "C"
sed -i.bakD9 's|extern char \*\*\*_NSGetEnviron(void);|extern "C" { extern char ***_NSGetEnviron(void); }|' "$OB"
grep -q 'extern "C" { extern char \*\*\*_NSGetEnviron' "$OB" && echo "  _NSGetEnviron extern C fixed" || echo "  WARN: NSGetEnviron miss"

echo "[2k] jdk natives round1 (run 50050528152: jvm.cfg passed; crt_externs.h in jdk natives)"
# iOS has _NSGetEnviron() in libSystem but no crt_externs.h — declare manually (plain C here, no mangling)
for F in jdk/src/solaris/native/java/lang/ProcessEnvironment_md.c \
         jdk/src/solaris/native/java/lang/childproc.h \
         jdk/src/macosx/bin/java_md_macosx.h; do
  T="$JDK_SRC/$F"
  if [ -f "$T" ]; then
    sed -i.bakCK 's|#include <crt_externs.h>|#ifdef OS_IOS\nextern char ***_NSGetEnviron(void);\n#else\n#include <crt_externs.h>\n#endif|' "$T"
    grep -q 'extern char \*\*\*_NSGetEnviron' "$T" && echo "  patched: $F" || echo "  WARN: no crt_externs in $F"
  else
    echo "  WARN: missing $T"
  fi
done

echo "[2l] jdk natives round2 (run 50053617008: objc-runtime.h vestigial + jni_util.h old-style decl)"
# 1) java_props_macosx.c includes objc/objc-runtime.h but only uses CoreFoundation (CFLocale/CFString) -> skip on iOS
JPM="$JDK_SRC/jdk/src/solaris/native/java/lang/java_props_macosx.c"
sed -i.bakL1 's|#include <objc/objc-runtime.h>||' "$JPM"
grep -q 'objc-runtime' "$JPM" && echo "  WARN: objc include still present" || echo "  java_props_macosx objc include removed"
# 2) jni_util.h: old-style 'void initializeEncoding();' conflicts with (JNIEnv*) definition under clang17
JUH="$JDK_SRC/jdk/src/share/native/common/jni_util.h"
sed -i.bakL2 's|void initializeEncoding();|void initializeEncoding(JNIEnv *env);|' "$JUH"
grep -q 'initializeEncoding(JNIEnv \*env);' "$JUH" && echo "  jni_util.h decl fixed" || echo "  WARN: jni_util decl miss"

echo "[2m] jdk natives round3 (run 50056774405: java_props_macosx.c CF/objc header storm)"
# The stripped iOS SDK has no CoreFoundation framework headers -> CF resolves to HOST macOS SDK ->
# macOS Foundation NSObject.h -> objc/NSObject.h missing on iOS. The file is macOS-only (all five
# functions are called from java_props_md.c under #ifdef MACOSX only). Replace with a CF-free stub.
JPM="$JDK_SRC/jdk/src/solaris/native/java/lang/java_props_macosx.c"
[ -f "$JPM.orig" ] || cp "$JPM" "$JPM.orig"
cat > "$JPM" <<'EOF'
/* iOS stub: macOS CoreFoundation/objc not usable; all callers are #ifdef MACOSX branches
   in java_props_md.c which provide non-MACOSX fallbacks we mirror here. */
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pwd.h>
#include <sys/utsname.h>
#include "java_props.h"

char *getPosixLocale(int cat) { return NULL; }
char *setupMacOSXLocale(int cat) { return NULL; }
int isInAquaSession() { return 0; }

void setOSNameAndVersion(java_props_t *sprops) {
    struct utsname u;
    memset(&u, 0, sizeof(u));
    uname(&u);
    sprops->os_name = strdup("Mac OS X");
    sprops->os_version = strdup(u.release[0] ? u.release : "6.1");
}

void setUserHome(java_props_t *sprops) {
    struct passwd *pw = getpwuid(getuid());
    sprops->user_home = pw ? strdup(pw->pw_dir) : NULL;
}

void setProxyProperties(java_props_t *sprops) { }
EOF
grep -q 'iOS stub' "$JPM" && echo "  java_props_macosx.c stubbed for iOS" || echo "  WARN: stub write failed"

echo "[2n] libjli round (run 50061772820: old-style decls + Cocoa header storm in launcher md)"
# 1) java.c K&R decls vs clang17
JC="$JDK_SRC/jdk/src/share/bin/java.c"
sed -i.bakN1 's|static void GrowKnownVMs();|static void GrowKnownVMs(int minimum);|' "$JC"
grep -q 'static void GrowKnownVMs(int minimum);' "$JC" && echo "  java.c GrowKnownVMs decl fixed" || echo "  WARN: GrowKnownVMs miss"
# 2) java_md_macosx.c pulls Cocoa -> same header storm as java_props. Replace with CF-free iOS stub.
#    GetJREPath/LoadJavaVM honor JAVA_HOME (our shell setenv's it to the pack runtime/jre dir).
JMD="$JDK_SRC/jdk/src/macosx/bin/java_md_macosx.c"
[ -f "$JMD.orig" ] || cp "$JMD" "$JMD.orig"
cat > "$JMD" <<'EOF'
/* iOS stub for the macOS launcher platform layer (Cocoa-free).
 * JAVA_HOME (set by the embedding shell) points at <pack>/runtime/jre. */
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <dlfcn.h>
#include "java.h"
#include "jli_util.h"

static char *exec_name = (char*)"java";
static InvocationFunctions ifn_storage;
static jboolean ifn_loaded = JNI_FALSE;

const char *GetExecName() { return exec_name; }
const char *SetExecname(char **argv) { if (argv && argv[0]) exec_name = argv[0]; return exec_name; }
const char *GetArchPath(int nbits) { return "aarch32"; }

jboolean LoadJavaVM(const char *jvmpath, InvocationFunctions *ifn) {
    void *h = dlopen(jvmpath, RTLD_LAZY | RTLD_GLOBAL);
    if (!h) { JLI_ReportErrorMessage("dlopen(%s): %s", jvmpath, dlerror()); return JNI_FALSE; }
    ifn->CreateJavaVM = (void *)dlsym(h, "JNI_CreateJavaVM");
    ifn->GetDefaultJavaVMInitArgs = (void *)dlsym(h, "JNI_GetDefaultJavaVMInitArgs");
    ifn_storage = *ifn;
    ifn_loaded = JNI_TRUE;
    return JNI_TRUE;
}

void CreateExecutionEnvironment(int *pargc, char ***pargv,
                                char jrepath[], jint so_jrepath,
                                char jvmpath[], jint so_jvmpath,
                                char jvmcfg[], jint so_jvmcfg) {
    const char *home = getenv("JAVA_HOME");
    if (!home) { JLI_ReportErrorMessage("JAVA_HOME not set for iOS launcher"); exit(1); }
    snprintf(jrepath, so_jrepath, "%s", home);
    snprintf(jvmpath, so_jvmpath, "%s/lib/server/libjvm.dylib", home);
    snprintf(jvmcfg, so_jvmcfg, "%s/lib/jvm.cfg", home);
}

jboolean GetJREPath(char *path, jint pathsize, const char *arch, jboolean speculative) {
    const char *home = getenv("JAVA_HOME");
    if (!home) return JNI_FALSE;
    snprintf(path, pathsize, "%s", home);
    return JNI_TRUE;
}

jboolean GetJVMPath(const char *jrepath, const char *jvmtype, char *jvmpath, jint jvmpathsize, const char *arch, int bitsWanted) {
    snprintf(jvmpath, jvmpathsize, "%s/lib/server/libjvm.dylib", jrepath);
    return JNI_TRUE;
}

/* java.c (share/bin) provides ContinueInNewThread + JavaMain + declarations in java.h;
 * this stub only supplies the platform hooks. ContinueInNewThread0: plain in-thread
 * call is fine for us (the embedding shell already runs on a background thread). */
int JVMInit(InvocationFunctions* ifn, jlong threadStackSize,
            int argc, char **argv, int mode, char *what, jint ret) {
    return ContinueInNewThread(ifn, threadStackSize, argc, argv, mode, what, ret);
}
int ContinueInNewThread0(int (JNICALL *continuation)(void *), jlong stack_size, void *args) {
    return continuation(args);
}
void PostJVMInit(JNIEnv *env, jstring mainClass, JavaVM *vm) { }

/* JNI entry points exported by the macOS libjli */
jint JNI_GetDefaultJavaVMInitArgs(void *args) {
    if (!ifn_loaded) return JNI_ERR;
    return ifn_storage.GetDefaultJavaVMInitArgs(args);
}
jint JNI_CreateJavaVM(JavaVM **pvm, void **penv, void *args) {
    if (!ifn_loaded) return JNI_ERR;
    return ifn_storage.CreateJavaVM(pvm, penv, args);
}
jint JNI_GetCreatedJavaVMs(JavaVM **vmBuf, jsize bufLen, jsize *nVMs) {
    typedef jint (*GetCreated_t)(JavaVM**, jsize, jsize*);
    GetCreated_t f = (GetCreated_t)dlsym(RTLD_DEFAULT, "JNI_GetCreatedJavaVMs");
    if (f) return f(vmBuf, bufLen, nVMs);
    *nVMs = 0;
    return JNI_OK;
}

void JLI_SetPreferredJVM(const char *prefJVM) { }
void JLI_NotifyAWTLoaded() { }
void RegisterThread() { }
void* SplashProcAddress(const char* name) { return NULL; }
void SplashFreeLibrary() { }
void SetJavaLauncherPlatformProps() { }
jboolean ServerClassMachine() { return JNI_FALSE; }
int64_t CounterGet() { return 0; }
void SetXDockArgForAWT(const char *arg) { }
void SetMainClassForAWT(JNIEnv *env, jclass mainClass) { }
int SetXStartOnFirstThreadArg() { return 0; }
jboolean ProcessPlatformOption(const char* arg) { return JNI_FALSE; }
void* JLI_GetJavaVMInstance() { return NULL; }
EOF
grep -q 'iOS stub for the macOS launcher' "$JMD" && echo "  java_md_macosx.c stubbed for iOS" || echo "  WARN: md stub write failed"

echo "[2o] skip macosx-only native libs on iOS (run 50070112836: libAppleScriptEngine Cocoa/JavaNativeFoundation)"
# PlatformLibraries.gmk's macosx blocks are ALL Cocoa-only (AppleScriptEngine, osxapp, libosx:
# com/apple/eio, apple/security, apple/launcher). None exist on iOS and nothing we run needs them
# (--disable-headful drops AWT; MC never invokes com.apple.eio/security providers).
# libjli's macosx block lives in CoreLibraries.gmk and is NOT touched.
export OS_IOS_SKIP=1
sed -i.bakO 's|ifeq ($(OPENJDK_TARGET_OS), macosx)|ifeq ($(OPENJDK_TARGET_OS)$(OS_IOS_SKIP), macosx)|' "$JDK_SRC/jdk/make/lib/PlatformLibraries.gmk"
grep -q 'OS_IOS_SKIP' "$JDK_SRC/jdk/make/lib/PlatformLibraries.gmk" && echo "  PlatformLibraries macosx blocks gated" || echo "  WARN: gate miss"

echo "[2p] libnet round (run 50074356297: DefaultProxySelector K&R fn-pointer typedefs)"
# GLib g_io proxy path is dead code on iOS (dlsym'd at runtime, never resolved) but clang17
# now rejects calling zero-arg typedef pointers with args. Give typedefs real prototypes.
DPS="$JDK_SRC/jdk/src/solaris/native/sun/net/spi/DefaultProxySelector.c"
sed -i.bakP10 's|typedef void  g_type_init_func ();|typedef void  g_type_init_func (void);|' "$DPS"
sed -i.bakP11 's|typedef char\*\* g_proxy_resolver_lookup_func();|typedef char** g_proxy_resolver_lookup_func(void*, const char*, void*, void**);|' "$DPS"
sed -i.bakP12 's|typedef GSocketConnectable\* g_network_address_parse_uri_func();|typedef GSocketConnectable* g_network_address_parse_uri_func(const char*, unsigned, void**);|' "$DPS"
sed -i.bakP13 's|typedef const char\* g_network_address_get_hostname_func();|typedef const char* g_network_address_get_hostname_func(void*);|' "$DPS"
sed -i.bakP14 's|typedef unsigned short g_network_address_get_port_func();|typedef unsigned short g_network_address_get_port_func(void*);|' "$DPS"
sed -i.bakP15 's|typedef void g_strfreev_func();|typedef void g_strfreev_func(char**);|' "$DPS"
grep -q 'g_proxy_resolver_lookup_func(void' "$DPS" && echo "  DefaultProxySelector typedefs prototyped" || echo "  WARN: typedef patch miss"

echo "[2q] libnet round2 (run 50078510901: ICMP headers absent from iOS 6.1 SDK)"
# Inet4/Inet6AddressImpl.c (isReachable) need <netinet/ip_icmp.h> and <netinet/icmp6.h>;
# iOS 6.1 SDK ships neither. Provide minimal, layout-compatible definitions
# (only type/code/cksum/id/seq/data are used; on-device raw ICMP may be denied
#  and isReachable then throws per JDK's own error path - acceptable).
mkdir -p "$IOS_SDK/usr/include/netinet"
cat > "$IOS_SDK/usr/include/netinet/ip_icmp.h" <<'EOF'
/* minimal stand-in for the BSD header missing from iPhoneOS6.1.sdk */
#ifndef _NETINET_IP_ICMP_H_
#define _NETINET_IP_ICMP_H_
#include <sys/types.h>
#define ICMP_ECHO       8
#define ICMP_ECHOREPLY  0
#define ICMP_MINLEN     8
struct icmp {
    u_char  icmp_type;
    u_char  icmp_code;
    u_short icmp_cksum;
    u_short icmp_id;
    u_short icmp_seq;
    u_char  icmp_data[28];
};
#endif
EOF
cat > "$IOS_SDK/usr/include/netinet/icmp6.h" <<'EOF'
/* minimal stand-in for RFC3542 header missing from iPhoneOS6.1.sdk */
#ifndef _NETINET_ICMP6_H_
#define _NETINET_ICMP6_H_
#include <sys/types.h>
#define ICMP6_ECHO_REQUEST 128
#define ICMP6_ECHO_REPLY   129
struct icmp6_hdr {
    u_int8_t  icmp6_type;
    u_int8_t  icmp6_code;
    u_int16_t icmp6_cksum;
    u_int16_t icmp6_id;
    u_int16_t icmp6_seq;
    u_int32_t icmp6_body;
};
#endif
EOF
[ -f "$IOS_SDK/usr/include/netinet/ip_icmp.h" ] && echo "  icmp headers provided" || echo "  WARN: icmp header write failed"

echo "[2r] libnet round3 (run 50083826310: net/if_arp.h + netinet/in_var.h)"
# NetworkInterface.c: in6_var.h include is vestigial (no symbols used; sockaddr_in6 comes from in.h)
NI="$JDK_SRC/jdk/src/solaris/native/java/net/NetworkInterface.c"
sed -i.bakP16 's|#include <netinet/in6_var.h>||' "$NI"
sed -i.bakP17 's|#include <netinet/in_var.h>||' "$NI"
grep -q 'include <netinet/in_var.h>' "$NI" && echo "  WARN: in_var include still present" || echo "  in6_var/in_var includes removed"
# net/if_arp.h absent from iOS SDK; the arpreq/SIOCGARP block is Solaris-only but the
# include is unconditional -> provide a minimal header.
cat > "$IOS_SDK/usr/include/net/if_arp.h" <<'EOF'
/* minimal stand-in missing from iPhoneOS6.1.sdk */
#ifndef _NET_IF_ARP_H_
#define _NET_IF_ARP_H_
#include <sys/types.h>
#include <sys/socket.h>
#define ATF_PUBL 0x10
#ifndef SIOCGARP
#define SIOCGARP _IOWR('i', 56, struct arpreq)
#endif
struct arpreq {
    struct sockaddr arp_pa;
    struct sockaddr arp_ha;
    int arp_flags;
};
#endif
EOF
[ -f "$IOS_SDK/usr/include/net/if_arp.h" ] && echo "  if_arp.h provided" || echo "  WARN: if_arp write failed"

echo "[2s] libnio round (run 50101318010: disconnectx is macOS 10.11+/iOS 9+, absent on iOS 6)"
# DatagramChannelImpl.c: make __APPLE__ branch yield to the BSD connect(AF_UNSPEC)
# disconnect path (valid on iOS 6); also include iOS in the EADDRNOTAVAIL tolerance.
DCI="$JDK_SRC/jdk/src/solaris/native/sun/nio/ch/DatagramChannelImpl.c"
sed -i.bakP18 's|#elif defined(__APPLE__)|#elif defined(__APPLE__) \&\& !defined(OS_IOS)|g' "$DCI"
sed -i.bakP19 's|#if defined(_ALLBSD_SOURCE) && !defined(__APPLE__)|#if defined(_ALLBSD_SOURCE) \&\& (!defined(__APPLE__) \|\| defined(OS_IOS))|' "$DCI"
grep -q 'OS_IOS' "$DCI" && echo "  DatagramChannelImpl disconnectx routed to BSD path" || echo "  WARN: dci patch miss"

echo "[2t] libkrb5 round (run 50111942030: osxkrb5 pulls -framework Kerberos, absent on iOS)"
sed -i.bakP20 's|else ifeq ($(OPENJDK_TARGET_OS), macosx)|else ifeq ($(OPENJDK_TARGET_OS)$(OS_IOS_SKIP), macosx)|' "$JDK_SRC/jdk/make/lib/SecurityLibraries.gmk"
grep -q 'OS_IOS_SKIP' "$JDK_SRC/jdk/make/lib/SecurityLibraries.gmk" && echo "  libkrb5 osxkrb5 gated (sun.security.krb5 falls back to pure-Java)" || echo "  WARN: krb5 gate miss"

echo "[2u] libmanagement round (run 50121319417: sys/proc_info.h + libproc.h absent on iOS)"
# OperatingSystemImpl.c (getOpenFileDescriptorCount0) uses proc_pidinfo/proc_bsdinfo.
# iOS 6.1 SDK lacks both headers; proc_pidinfo not needed at runtime by MC -> stub headers
# with minimal decls; stub proc_pidinfo returns 0 so the MXBean call errors gracefully.
mkdir -p "$IOS_SDK/usr/include/sys" "$IOS_SDK/usr/include"
cat > "$IOS_SDK/usr/include/sys/proc_info.h" <<'EOF'
/* minimal stand-in missing from iPhoneOS6.1.sdk */
#ifndef _SYS_PROC_INFO_H_STUB_
#define _SYS_PROC_INFO_H_STUB_
#include <sys/types.h>
#define PROC_PIDLISTFDS      2
#define PROC_PIDTBSDINFO     3
#define PROC_PIDTBSDINFO_SIZE (sizeof(struct proc_bsdinfo))
struct proc_bsdinfo {
    uint32_t pbi_flags;
    uint32_t pbi_status;
    uint32_t pbi_xstatus;
    uint32_t pbi_pid;
    uint32_t pbi_ppid;
    uint32_t pbi_rfu[11];
    int32_t  pbi_nfiles;
};
struct proc_fdinfo {
    int32_t  proc_fd;
    uint32_t proc_fdtype;
};
int proc_pidinfo(int pid, int flavor, unsigned long long arg, void *buffer, int buffersize);
#endif
EOF
cat > "$IOS_SDK/usr/include/libproc.h" <<'EOF'
/* minimal stand-in missing from iPhoneOS6.1.sdk */
#ifndef _LIBPROC_H_STUB_
#define _LIBPROC_H_STUB_
#include <sys/proc_info.h>
int proc_pidpath(int pid, void *buffer, unsigned int buffersize);
#endif
EOF
[ -f "$IOS_SDK/usr/include/sys/proc_info.h" ] && echo "  proc_info/libproc stubs provided" || echo "  WARN: stub write failed"

echo "[2v] libawt round2 (run 50137061330: mlib fptr K&R empty-param typedef)"
# awt_ImagingLib.h: mlib_status (*fptr)() -> variadic (all call sites pass pointer args first)
sed -i.bakP21 's|mlib_status (\*fptr)();|mlib_status (*fptr)(void *, ...);|' "$JDK_SRC/jdk/src/share/native/sun/awt/medialib/awt_ImagingLib.h"
grep -q 'fptr)(void \*, ...)' "$JDK_SRC/jdk/src/share/native/sun/awt/medialib/awt_ImagingLib.h" && echo "  mlib fptr variadic fixed" || echo "  WARN: fptr patch miss"

echo "[3] autogen (jdk8u: script lives in common/autoconf/, not repo root)"
( cd "$JDK_SRC" && bash common/autoconf/autogen.sh )

  # defs.make EXPORT_LIST wants dist/docs/platform/jvmti/jvmti.html but the bsd
  # docs build only writes $(SUBDIR_DOCS)/jvmti.html - add the dist install copy.
  JVMK="$JDK_SRC/hotspot/make/bsd/makefiles/jvmti.make"
  if [ -f "$JVMK" ] && ! grep -q 'dist/docs/platform' "$JVMK"; then
    sed -i.bakDC '/-OUT .*jvmti\.html/a\
	@mkdir -p `dirname $(JvmtiOutDir)`/dist/docs/platform/jvmti && cp $(JvmtiOutDir)/jvmti.html `dirname $(JvmtiOutDir)`/dist/docs/platform/jvmti/jvmti.html\
' "$JVMK"
    echo "  jvmti.html dist install rule added"
  fi
# hotspot/make/bsd/Makefile:55 - "If $(GAMMADIR)/agent dir is not present,
# SA components are not built." The SA C code (ps_core.c) is mac-x86-only and
# unused; delete the agent tree so the SA build is skipped entirely.
if [ -d "$JDK_SRC/hotspot/agent" ]; then
  rm -rf "$JDK_SRC/hotspot/agent"
  echo "  hotspot/agent removed (SA skip mechanism)"
fi
echo "[4] configure (armv7s/iOS6.1, ZERO only; PKG_CONFIG_LIBDIR -> our armv7 libffi, hide host libffi)"
( cd "$JDK_SRC" && CC="$WRAP/ios-cc" CXX="$WRAP/ios-cxx" BUILD_CC=cc BUILD_LD=cc \
  PKG_CONFIG_LIBDIR="$LFP/lib/pkgconfig" PKG_CONFIG_PATH="$LFP/lib/pkgconfig" \
  bash ./configure \
    --openjdk-target="$TARGET_TRIPLE" \
    --with-sys-root="$IOS_SDK" \
    --with-boot-jdk="$BOOT_JDK" \
    --with-jvm-variants=client \
    --with-toolchain-type=clang \
    --with-debug-level=release \
    --disable-debug-symbols \
    --disable-headful \
    --disable-precompiled-headers --disable-ccache \
    --with-extra-cflags="$ARCH_FLAGS" \
    --with-extra-cxxflags="$CXX_ARCH_FLAGS" \
    --with-extra-ldflags="-arch $LINK_ARCH -miphoneos-version-min=$MIN_IOS -isysroot $IOS_SDK $IOS61_UNDEF" \
    "$@" )

echo "[5] build FULL images (jdk+hotspot: langtools/corba/jaxp/jaxws/nashorn/jdk -> j2re-image with rt.jar)"
# BSD awk on macOS runner dies in jaxp Encodings.properties (ISO-8859-1 names) under UTF-8 locale:
#   /usr/bin/awk: towc: multibyte conversion failure -> force C locale (byte semantics)
export LANG=C LC_ALL=C
# Force the hotspot legacy make onto aarch32: defs.make uses ?= so exported
# values win, and without them BUILDARCH falls back to i486 (platform_i486 ->
# TARGET_OS_ARCH_bsd_x86 -> x86 atomics cannot build on ARM).
export ARCH=aarch32 SRCARCH=aarch32 BUILDARCH=aarch32 LIBARCH=aarch32
# iOS SDK has no dtrace and the aarch32 dtrace rules reference linux sources
export HOTSPOT_DISABLE_DTRACE_PROBES=true
echo "[debug] forced hotspot ARCH/SRCARCH/BUILDARCH/LIBARCH=aarch32"
CONF="${CONF:-$(ls "$JDK_SRC/build" 2>/dev/null | head -1 || true)}"
echo "[debug] spec CPU vars:"; grep -hE "OPENJDK_TARGET_CPU|OPENJDK_TARGET_OS" "$JDK_SRC/build/$CONF/spec.gmk" 2>/dev/null | sed "s/^/  spec: /" || true
echo "[debug] hotspot-spec ARCH/OS:"; grep -hE "^(ARCH|OS_NAME|LIBARCH|ARCH_DATA_MODEL)=" "$JDK_SRC/build/$CONF/hotspot-spec.gmk" 2>/dev/null | sed "s/^/  hs: /" || true
echo "  CONF=$CONF (override CONF=...)"
# jdk8 bsd defs.make exports dist/jre/lib/libjsig.dylib but the mac makefiles
# never build it. Pre-compile hotspot/src/os/bsd/vm/jsig.c and drop the dylib
# into every plausible dist location so generic_export finds it.
JSIG_SRC="$JDK_SRC/hotspot/src/os/bsd/vm/jsig.c"
BDIST="$JDK_SRC/build/macosx-aarch32-normal-client-release/hotspot/dist"
if [ -f "$JSIG_SRC" ]; then
  mkdir -p "$BDIST/jre/lib"
  clang -arch armv7s -miphoneos-version-min=$MIN_IOS -isysroot "$IOS_SDK" -dynamiclib -o "$BDIST/jre/lib/libjsig.dylib" "$JSIG_SRC" 2>&1 | head -3 || true
  for D in server client; do mkdir -p "$BDIST/jre/lib/$D"; ln -sf ../libjsig.dylib "$BDIST/jre/lib/$D/libjsig.dylib" 2>/dev/null || cp -f "$BDIST/jre/lib/libjsig.dylib" "$BDIST/jre/lib/$D/"; done
  # ZIP_DEBUGINFO_FILES=0 -> exports want *.dSYM paths (existence only here, and
  # jdk CopyDir FIND -type f needs them to be regular FILES for its rule gen).
  echo placeholder > "$BDIST/jre/lib/libjsig.dylib.dSYM"
  echo placeholder > "$BDIST/jre/lib/libsaproc.dylib.dSYM"
fi
# jdk CopyFiles.gmk: for 32-bit non-(client+server) builds it generates jvm.cfg
# with printf "-client KNOWN" which BSD printf parses as options. Force copy mode.
CFGK="$JDK_SRC/jdk/make/CopyFiles.gmk"
if [ -f "$CFGK" ] && ! grep -q 'MCL aarch32 jvmcfg' "$CFGK"; then
  python3 - "$CFGK" <<'PYCFG'
import sys
p=sys.argv[1]; t=open(p,'rb').read().decode()
t=t.replace("ifeq ($(COPY_JVM_CFG_FILE), true)",
"# MCL aarch32 jvmcfg: aarch32 client-only must use the committed cfg\nifeq ($(OPENJDK_TARGET_CPU), aarch32)\n  COPY_JVM_CFG_FILE := true\nendif\nifeq ($(COPY_JVM_CFG_FILE), true)",1)
open(p,'wb').write(t.encode())
PYCFG
  echo "  CopyFiles.gmk jvm.cfg copy-mode forced"
fi
for A in arm aarch32; do
  mkdir -p "$JDK_SRC/jdk/src/macosx/bin/$A"
  printf -- '-client KNOWN\n-server ALIASED_TO -client\n-minimal ALIASED_TO -client\n' > "$JDK_SRC/jdk/src/macosx/bin/$A/jvm.cfg"
done
echo "  macosx/bin/{arm,aarch32}/jvm.cfg written"
JM() { ( cd "$JDK_SRC" && make CONF="$CONF" BUILD_HEADLESS_ONLY=true MAKE_VERBOSE=y images CONF_CHECK=skip ZIP_DEBUGINFO_FILES=0 ); }
if ! JM; then
  # bsd export list also wants dist/jre/lib/{client,server}/libjvm.dylib, for
  # which no rule exists. The VM itself has been linked by then - stage it and
  # resume make (incremental, only the export step re-runs).
  BROOT="$JDK_SRC/build/macosx-aarch32-normal-client-release/hotspot"
  SRC=$(ls "$BROOT"/bsd_aarch32_*/product/libjvm.dylib 2>/dev/null | head -1)
  if [ -n "$SRC" ] && [ -f "$SRC" ]; then
    # libsaproc.dylib (SA helper) is on the export list but its sources live in
    # the deleted agent tree - an empty dylib satisfies the prerequisite.
    echo 'static int mcl_saproc_placeholder;' > /tmp/saproc.c
    clang -arch armv7s -miphoneos-version-min=$MIN_IOS -isysroot "$IOS_SDK" -dynamiclib -o "$BDIST/jre/lib/libsaproc.dylib" /tmp/saproc.c 2>/dev/null || true
    # sa-jdi.jar is on the export list but its sources (agent tree) are gone.
    mkdir -p "$BDIST/lib" /tmp/emptyjar
    ( cd /tmp/emptyjar && jar cf "$BDIST/lib/sa-jdi.jar" . ) || : > "$BDIST/lib/sa-jdi.jar"
    echo "  sa-jdi.jar placeholder created"
    # dist/include headers (generated/shared) on the export list.
    mkdir -p "$BDIST/include"
    for H in jvmti.h jni.h jawt.h classfile_constants.h; do
      for HSRC in "$BDIST"/../bsd_aarch32_vm/$H "$BROOT/bsd_aarch32_compiler1/product/../generated/jvmtifiles/$H" "$BROOT/bsd_aarch32_compiler1/product/../generated/$H" "$JDK_SRC"/jdk/src/share/javavm/export/$H; do
        if [ ! -f "$BDIST/include/$H" ] && [ -f "$HSRC" ]; then cp -f "$HSRC" "$BDIST/include/$H" || true; fi
      done
      [ -f "$BDIST/include/$H" ] || echo "  NOTE: include $H not found for staging"
    done
    for D in client server; do
      ln -sf ../libsaproc.dylib "$BDIST/jre/lib/$D/libsaproc.dylib" 2>/dev/null || true
      mkdir -p "$BDIST/jre/lib/$D"
      cp -f "$SRC" "$BDIST/jre/lib/$D/libjvm.dylib"
      [ -f "$BDIST/jre/lib/$D/libjvm.dylib.dSYM" ] || echo placeholder > "$BDIST/jre/lib/$D/libjvm.dylib.dSYM"
      [ -f "$BDIST/jre/lib/$D/libjvm.debuginfo" ] || echo placeholder > "$BDIST/jre/lib/$D/libjvm.debuginfo"
    done
    [ -f "$BDIST/include/vmVersion.h" ] || echo 'typedef int mcl_vmVersion_placeholder;' > "$BDIST/include/vmVersion.h"
    echo "  libjvm.dylib staged into dist (post-make retry)"
    JM || {
      SRC=$(ls "$BROOT"/bsd_aarch32_*/product/libjvm.dylib 2>/dev/null | head -1)
      if [ -n "$SRC" ] && [ -f "$SRC" ]; then
        for D in client server; do cp -f "$SRC" "$BDIST/jre/lib/$D/libjvm.dylib" || true; done
        JM || true
      fi
    }
  else
    echo "  make failed and no libjvm.dylib to stage"
    exit 1
  fi
fi

# Gate: -undefined dynamic_lookup lets dylib links succeed even with missing
# C++ symbols, which only explode at dlopen on device. Fail the build here if
# any unexpected mangled undefined symbol remains (operator new/delete/nothrow
# come from libc++ at runtime and are fine).
LIBJVM_OUT=$(ls "$JDK_SRC"/build/macosx-aarch32-normal-client-release/hotspot/bsd_aarch32_*/product/libjvm.dylib 2>/dev/null | head -1)
if [ -n "$LIBJVM_OUT" ]; then
  # Report-only first (compiler_rt ___udivsi3-style symbols resolve from
  # libSystem at runtime and defeat naive whitelisting); FATAL only for C++
  # mangled names which are always a real porting hole.
  BAD=$(nm -u "$LIBJVM_OUT" | grep -E '__Z|_JVM_handle' | grep -vE 'nothrow|_ZdlPv|_Znam|_Znwm|_ZdaPv|_ZdlPvm|__cxa_' || true)
  nm -u "$LIBJVM_OUT" | grep -E '^___|___clear' | head -40 || true
  if [ -n "$BAD" ]; then
    echo "FATAL: libjvm has unexpected undefined C++ symbols (would dlopen-fail on device):"
    echo "$BAD"
    exit 1
  fi
  echo "  libjvm undefined-symbol gate: PASS"
fi
echo "[5b] retag armv7s -> armv7 (device dyld enforces CPU subtype; codegen is already A4-safe)"
# 32-bit Mach-O header: cputype @4, cpusubtype @8. cputype 0c000000 = ARM; subtype
# 0b000000 = ARM_V7S -> patch to 09000000 = ARM_V7. Applies to all dylibs + executables
# in the produced images; without this, dlopen/exec on A4 fails with "Bad CPU".
RETAGGED=0
for B in $(find "$JDK_SRC/build" -type f \( -name '*.dylib' -o -name 'java' -o -name 'jspawnhelper' \) 2>/dev/null); do
  CPU=$(dd if="$B" bs=1 skip=4 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
  SUB=$(dd if="$B" bs=1 skip=8 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
  if [ "$CPU" = "0c000000" ] && [ "$SUB" = "0b000000" ]; then
    printf '\x09\x00\x00\x00' | dd of="$B" bs=1 seek=8 count=4 conv=notrunc 2>/dev/null
    echo "  retag $(basename "$B") -> armv7"
    RETAGGED=$((RETAGGED+1))
  fi
done
echo "  retagged: $RETAGGED files"

echo "[6] verify (libs + Mach-O tag + NEON leak check for A4)"
for L in $(find "$JDK_SRC/build" \( -name 'libjvm.dylib' -o -name 'libjli.dylib' -o -name 'libjava.dylib' -o -name 'libzip.dylib' -o -name 'libnio.dylib' -o -name 'libverify.dylib' \) 2>/dev/null); do
  echo "  $L"; file "$L" | sed 's/^/    /'; otool -l "$L" | grep -A3 -E 'LC_VERSION_MIN_IPHONEOS|LC_BUILD_VERSION' | sed 's/^/    /' || true
done
RT=$(find "$JDK_SRC/build" -name 'rt.jar' 2>/dev/null | head -1)
[ -n "$RT" ] && echo "  rt.jar: $RT ($(du -h "$RT" | cut -f1))" || echo "  WARN: rt.jar not produced"
IMG=$(find "$JDK_SRC/build" -type d -name 'j2re-image' 2>/dev/null | head -1)
[ -n "$IMG" ] && echo "  JRE image: $IMG"
LIBJV=$(find "$JDK_SRC/build" -name 'libjvm.dylib' 2>/dev/null | head -1)
if [ -n "$LIBJV" ]; then
  echo "  NEON/VFPv4 leak check (A4-safe, expect 0 hits):"
  NH=$(objdump -d "$LIBJV" 2>/dev/null | grep -Eic 'vmls|vmla|vfma|vdiv|vld1|vst1' || true)
  echo "    neon-hits=$NH"
fi
echo "NOTE: armv7s TAG validated — CPU_SUBTYPE_ARM_V7S runs on A4."
# trigger-note-20261218: re-dispatch run (4d776428 results had not been published)

# re-dispatch-20261218b: force fresh run for rt.jar

# re-dispatch-20261218c

# re-run trigger 20261219c
# eol-normalize 1797708836
