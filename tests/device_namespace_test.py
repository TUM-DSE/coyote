#!/usr/bin/env python3
"""Execute real host constructors with mocked IPC/open/access; never access devices."""
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as directory:
    tmp = Path(directory)
    stub = tmp / 'boost/interprocess/sync/named_mutex.hpp'
    stub.parent.mkdir(parents=True)
    stub.write_text(r'''
#pragma once
#include <string>
#include <vector>
inline std::vector<std::string> mutexes, removed;
namespace boost { namespace interprocess {
struct open_or_create_t {};
inline open_or_create_t open_or_create;
class named_mutex {
public:
 named_mutex(open_or_create_t, const char *name) { mutexes.emplace_back(name); }
 static bool remove(const char *name) { removed.emplace_back(name); return true; }
 void lock() {} void unlock() {}
};
}}
''')
    (tmp / 'test.cpp').write_text(r'''
#include <coyote/cThread.hpp>
#include <coyote/cRcnfg.hpp>
#include <coyote/cResidentServiceControl.hpp>
#include <cassert>
#include <cerrno>
#include <iostream>
#include <set>
std::vector<std::string> opened, probed;
std::set<std::string> nodes; // device nodes that "exist" for namespace detection
bool allow_open=false;
extern "C" int __wrap_open(const char *path, int flags, ...) {
 opened.emplace_back(path); errno=ENOENT; return allow_open ? 123 : -1;
}
extern "C" int __wrap_access(const char *path, int mode) {
 probed.emplace_back(path);
 if (nodes.count(path)) return 0;
 errno=ENOENT; return -1;
}
extern "C" int __wrap_close(int fd) { assert(fd==123); return 0; }
std::string last_error;
template<class F> void fails(F f) {
 bool failed=false; try { f(); } catch(const std::exception&e) { failed=true; last_error=e.what(); }
 assert(failed);
}
void reset() { opened.clear(); mutexes.clear(); probed.clear(); }
std::vector<std::string> paths(const std::string &p) {
 return {"/dev/"+p+"_7_v3", "/dev/"+p+"_7_reconfig", "/dev/"+p+"_7_reconfig"};
}
std::vector<std::string> mutex_names(const std::string &p) {
 std::string m=p=="coyote_fpga" ? "" : p+"_";
 return {m+"mutex_dev_7_vfpa_3",m+"reconfig_mtx"};
}
void constructAll() {
 fails([]{ coyote::cThread t(3,getpid(),7); });
 fails([]{ coyote::cRcnfg r(7); });
 fails([]{ coyote::cResidentServiceControl s(7); });
}
int main() {
 for(const char *prefix : {"coyote_fpga", "coyote_ultrascale_plus_fpga", "coyote_versal_fpga"}) {
  setenv("COYOTE_DEVICE_PREFIX",prefix,1);
  mutexes.clear(); opened.clear(); constructAll();
  std::string p=prefix;
  assert((opened==std::vector<std::string>{"/dev/"+p+"_7_v3", "/dev/"+p+"_7_reconfig", "/dev/"+p+"_7_reconfig"}));
  std::string m=p=="coyote_fpga" ? "" : p+"_";
  assert((mutexes==std::vector<std::string>{m+"mutex_dev_7_vfpa_3",m+"reconfig_mtx"}));
 }
 // An explicit prefix never looks at which nodes exist.
 assert(probed.empty());
 nodes={"/dev/coyote_fpga_7_reconfig"}; setenv("COYOTE_DEVICE_PREFIX","coyote_versal_fpga",1);
 reset(); constructAll();
 assert(opened==paths("coyote_versal_fpga") && probed.empty());
 // Without a prefix the namespace is the one whose device node exists, per device.
 unsetenv("COYOTE_DEVICE_PREFIX");
 for(const char *prefix : {"coyote_fpga", "coyote_ultrascale_plus_fpga", "coyote_versal_fpga"}) {
  std::string p=prefix;
  nodes={"/dev/"+p+"_7_reconfig", "/dev/coyote_fpga_0_reconfig"}; // another board as device 0
  reset(); constructAll();
  assert(opened==paths(p));
  assert(mutexes==mutex_names(p));
 }
 // No Coyote node for this device: a clear error before any open or IPC object.
 for(const std::set<std::string> &none : {std::set<std::string>{}, std::set<std::string>{"/dev/coyote_versal_fpga_0_reconfig"}}) {
  nodes=none; reset(); constructAll();
  assert(opened.empty() && mutexes.empty());
  assert(last_error.find("No Coyote device 7")!=std::string::npos);
  assert(last_error.find("COYOTE_DEVICE_PREFIX")!=std::string::npos);
 }
 // Both schemes for the same device index: ambiguous, never a guess.
 nodes={"/dev/coyote_fpga_7_reconfig", "/dev/coyote_versal_fpga_7_reconfig"};
 reset(); constructAll();
 assert(opened.empty() && mutexes.empty());
 assert(last_error.find("ambiguous")!=std::string::npos);
 assert(last_error.find("COYOTE_DEVICE_PREFIX")!=std::string::npos);
 nodes.clear();
 std::string longest(64,'x');
 setenv("COYOTE_DEVICE_PREFIX",longest.c_str(),1);
 assert(coyote::cDeviceNamespace(0).regionPath(0,0)=="/dev/"+longest+"_0_v0");
 for(const std::string bad : {std::string(""),std::string("../coyote_fpga"),std::string("/dev/coyote_fpga"),std::string("a b"),std::string("a-b"),std::string(65,'x')}) {
  setenv("COYOTE_DEVICE_PREFIX",bad.c_str(),1); opened.clear(); mutexes.clear();
  constructAll(); assert(opened.empty() && mutexes.empty());
 }
 setenv("COYOTE_DEVICE_PREFIX","coyote_versal_fpga",1);
 coyote::cDeviceNamespace snapshot(0);
 removed.clear(); allow_open=true;
 { coyote::cRcnfg r(7); setenv("COYOTE_DEVICE_PREFIX","coyote_fpga",1); }
 assert(removed.empty()); // Must not unlink a legacy or still-used explicit mutex.
 assert(snapshot.regionPath(0,0)=="/dev/coyote_versal_fpga_0_v0");
 assert(snapshot.reconfigurationPath(0)=="/dev/coyote_versal_fpga_0_reconfig");
 assert(snapshot.regionMutex(0,0)=="coyote_versal_fpga_mutex_dev_0_vfpa_0");
 assert(snapshot.reconfigurationMutex()=="coyote_versal_fpga_reconfig_mtx");
 fails([&]{ snapshot.regionPath(0,-1); });
 fails([&]{ snapshot.regionMutex(0,-1); });
 { coyote::cRcnfg r(7); }
 for (const auto &name : removed) assert(name=="reconfig_mtx");
 // A detected namespace is kept for the object's lifetime, like an explicit one.
 unsetenv("COYOTE_DEVICE_PREFIX"); nodes={"/dev/coyote_versal_fpga_7_reconfig"}; removed.clear();
 { coyote::cRcnfg r(7); nodes={"/dev/coyote_fpga_7_reconfig"}; }
 assert(removed.empty());
 std::cout<<"PASS: three real APIs, all family paths and mutex identities, namespace detection from existing nodes (none/ambiguous fail), fail-closed invalid prefix, no fallback, stable destructor namespace\n";
}
''')
    command = [os.environ.get('CXX', 'c++'), '-std=c++17', '-O1', '-pthread',
               '-fsanitize=address,undefined', '-fno-omit-frame-pointer',
               '-I'+str(tmp), '-I'+str(root/'sw/include'),
               str(tmp/'test.cpp')]
    command += [str(root/'sw/src'/name) for name in
                ['cThread.cpp','cRcnfg.cpp','cResidentServiceControl.cpp']]
    command += ['-Wl,--wrap=open', '-Wl,--wrap=close', '-Wl,--wrap=access', '-o', str(tmp/'test')]
    subprocess.run(command, check=True)
    subprocess.run([str(tmp/'test')], check=True, timeout=30)
