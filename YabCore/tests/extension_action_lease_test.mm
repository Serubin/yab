#import <Foundation/Foundation.h>
#include <cassert>
#include <functional>
#include <map>
#include <string>
#include <vector>

// Just enough of YabCore for ext_actions.inc's lease, which is included as it is.
struct Tab {};
using Completion = std::function<void(NSDictionary*, NSString*)>;
struct ExtensionWorker { std::string tab, extension, session; };
static std::map<std::string, Tab> tabs = {{"tab-1", {}}};
static std::map<std::string, ExtensionWorker> extensionWorkers;
static std::map<std::string, int> extensionOpening;
static double now = 0;
static double Now() { return now; }
static void Ignore(NSDictionary*, NSString*) {}
static std::vector<std::string> detached, forgotten;
static void ExtensionCDP(Tab&, NSString* method, NSDictionary* params, Completion) {
  detached.push_back(std::string(method.UTF8String) + " " + [params[@"sessionId"] UTF8String]);
}
static void ExtensionForgetSession(std::string session, NSString*) { forgotten.push_back(session); }

// The 31 s timer runs when the test says, after the caller's key is gone.
static std::vector<dispatch_block_t> timers;
#define dispatch_after(when, queue, block) timers.push_back(block)

#include "lease.inc"

int main() { @autoreleasepool {
  std::string key = "Default:abcdefghijklmnopabcdefghijklmnop";
  extensionWorkers[key] = {"tab-1", "abcdefghijklmnopabcdefghijklmnop", "session-1"};
  {
    // As ExtensionActionCollect calls it: the key is a capture of a callback
    // that is destroyed when the callback returns.
    std::function<void()> callback = [leaseKey = key] { ExtensionActionLease(leaseKey); };
    callback();
  }
  now = 31;
  for (auto& timer : timers) timer();
  assert(!extensionActionLeases.count(key));
  assert(detached == std::vector<std::string>{"Target.detachFromTarget session-1"});
  assert(forgotten == std::vector<std::string>{"session-1"});
} }
