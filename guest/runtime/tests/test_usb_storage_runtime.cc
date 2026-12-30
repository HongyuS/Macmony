// Host ASan/UBSan unit tests for runtime/usb_util.h (USB storage uevent relay,
// external storage mount path & SELinux option stripping, /proc/mounts rewrite).
#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>

#include "../../../runtime/usb_util.h"

static std::string make_uevent(std::initializer_list<const char*> kvs) {
    std::string s;
    for (const char* kv : kvs) {
        s.append(kv);
        s.push_back('\0');
    }
    return s;
}

static void test_uev_want() {
    auto sda = make_uevent({
        "add@/devices/platform/40000000.pci/pci0000:00/0000:00:0c.0/usb4/4-1/block/sda",
        "ACTION=add",
        "SUBSYSTEM=block",
        "DEVNAME=sda",
        "DEVTYPE=disk",
    });
    assert(msh_usb::uev_want(sda.data(), (long)sda.size()));

    auto sda1 = make_uevent({
        "ACTION=add",
        "SUBSYSTEM=block",
        "DEVNAME=sda1",
        "DEVTYPE=partition",
    });
    assert(msh_usb::uev_want(sda1.data(), (long)sda1.size()));

    auto usb = make_uevent({
        "ACTION=add",
        "SUBSYSTEM=usb",
        "DEVNAME=bus/usb/004/002",
        "DEVTYPE=usb_device",
    });
    assert(msh_usb::uev_want(usb.data(), (long)usb.size()));

    // Internal Virtio-BLK / loop / ram / zram disks MUST be excluded.
    for (const char* dev : {"vda", "vda1", "/dev/vda", "loop0", "ram0", "zram0"}) {
        std::string dn = std::string("DEVNAME=") + dev;
        auto ev = make_uevent({"ACTION=add", "SUBSYSTEM=block", dn.c_str()});
        assert(!msh_usb::uev_want(ev.data(), (long)ev.size()));
    }

    // Unrelated subsystems (e.g. input, power_supply) MUST NOT be relayed here.
    auto inp = make_uevent({"ACTION=add", "SUBSYSTEM=input", "DEVNAME=input/event0"});
    assert(!msh_usb::uev_want(inp.data(), (long)inp.size()));
    std::printf("PASS test_uev_want\n");
}

static void test_is_ext_mnt() {
    assert(msh_usb::is_ext_mnt("/mnt/data/external/6B34-CECF"));
    assert(msh_usb::is_ext_mnt("/mnt/data/external_fuse/6B34-CECF"));
    assert(msh_usb::is_ext_mnt("/mnt/data/dvr/disk0"));
    assert(msh_usb::is_ext_mnt("/mnt/data/voldata/data"));
    assert(!msh_usb::is_ext_mnt("/mnt/data/external"));
    assert(!msh_usb::is_ext_mnt("/mnt/hmdfs/100/account"));
    assert(!msh_usb::is_ext_mnt("/storage/media/100"));
    assert(!msh_usb::is_ext_mnt("/"));
    std::printf("PASS test_is_ext_mnt\n");
}

static void test_strip_se_opts() {
    char out[256];

    msh_usb::strip_se_opts(
        "fd=12,rootmode=40000,default_permissions,allow_other,user_id=0,group_id=0,context=u:object_r:mnt_external_file:s0",
        out, sizeof(out));
    assert(std::strcmp(out, "fd=12,rootmode=40000,default_permissions,allow_other,user_id=0,group_id=0") == 0);

    msh_usb::strip_se_opts("context=u:object_r:mnt_external_file:s0,noacl", out, sizeof(out));
    assert(std::strcmp(out, "noacl") == 0);

    msh_usb::strip_se_opts("context=\"u:object_r:hmdfs:s0\",fscontext=u:object_r:hmdfs:s0", out, sizeof(out));
    assert(std::strcmp(out, "") == 0);

    msh_usb::strip_se_opts("uid=1006,gid=1006,dmask=0006,fmask=0007,utf8", out, sizeof(out));
    assert(std::strcmp(out, "uid=1006,gid=1006,dmask=0006,fmask=0007,utf8") == 0);

    // Tight buffer truncation must stay NUL-terminated without overflow.
    char tiny[12];
    msh_usb::strip_se_opts("rw,uid=1006,gid=1006", tiny, sizeof(tiny));
    assert(std::strcmp(tiny, "rw,uid=1006") == 0);
    std::printf("PASS test_strip_se_opts\n");
}

static void test_strip_proc_mounts_line() {
    const char* root = "/mnt/rootfs/root";
    const int rlen = (int)std::strlen(root);
    char out[512];

    const char* l1 = "/mnt/rootfs/root/dev/block/vol-8-1 /mnt/rootfs/root/mnt/data/external/MACUSB vfat rw,utf8 0 0\n";
    int n1 = msh_usb::strip_proc_mounts_line(l1, (int)std::strlen(l1), root, rlen, out, sizeof(out));
    out[n1] = 0;
    assert(std::strcmp(out, "/dev/block/vol-8-1 /mnt/data/external/MACUSB vfat rw,utf8 0 0\n") == 0);

    // FUSE mount with device="fuse" and mountpoint under $ROOT
    const char* l2 = "/dev/fuse /mnt/rootfs/root/mnt/data/external_fuse/MACUSB fuse rw 0 0\n";
    int n2 = msh_usb::strip_proc_mounts_line(l2, (int)std::strlen(l2), root, rlen, out, sizeof(out));
    out[n2] = 0;
    assert(std::strcmp(out, "/dev/fuse /mnt/data/external_fuse/MACUSB fuse rw 0 0\n") == 0);

    // Rootfs itself and non-root lines must stay untouched.
    const char* l3 = "/dev/vda /mnt/rootfs ext4 rw,noatime 0 0\n";
    int n3 = msh_usb::strip_proc_mounts_line(l3, (int)std::strlen(l3), root, rlen, out, sizeof(out));
    out[n3] = 0;
    assert(std::strcmp(out, l3) == 0);

    // Column >= 2 must NOT be rewritten.
    const char* l4 = "none /mnt/rootfs/root/mnt/data/external/x fuseblk rw,opt=/mnt/rootfs/root/foo 0 0\n";
    int n4 = msh_usb::strip_proc_mounts_line(l4, (int)std::strlen(l4), root, rlen, out, sizeof(out));
    out[n4] = 0;
    assert(std::strcmp(out, "none /mnt/data/external/x fuseblk rw,opt=/mnt/rootfs/root/foo 0 0\n") == 0);
    std::printf("PASS test_strip_proc_mounts_line\n");
}

int main() {
    test_uev_want();
    test_is_ext_mnt();
    test_strip_se_opts();
    test_strip_proc_mounts_line();
    std::printf("ALL_TESTS_PASSED (4/4)\n");
    return 0;
}
