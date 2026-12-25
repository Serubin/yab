#import <Foundation/Foundation.h>
#include <algorithm>
#include <cassert>
#include <deque>
#include <map>
#include <string>
#include <utility>
#include <vector>

// Just enough of YabCore for owncef_native.inc's popup lease, included as it is.
struct Tab { std::string id, profile; bool internal = false; };
static std::map<std::string, Tab> tabs = {{"tab-1", {"tab-1", "Default", false}}, {"tab-2", {"tab-2", "Default", true}}};
static std::map<std::string, std::pair<int, std::string>> extensionPopups;
static std::map<std::string, Tab> nativePopupInputs;
static std::vector<std::pair<std::string, NSDictionary*>> events;
static void Event(NSString*, Tab* owner, NSDictionary* row) { events.push_back({owner->id, row}); }

// What is put off to the main queue runs when the test says.
static std::vector<dispatch_block_t> queued;
#define dispatch_async(queue, block) queued.push_back(block)

#include "popup_lease.inc"

static void PopupTrace(NSString*) {}
static const std::string kExtension = "abcdefghijklmnopabcdefghijklmnop";
static void Shown(const std::string& token, int number, const std::string& owner) {
  nativePopupLeases.emplace(token, NativePopupLease{owner, kExtension, "", "", false});
  extensionPopups[token] = {number, owner};
}
static void RunQueued() {
  auto now = std::move(queued);
  queued.clear();
  for (auto& block : now) block();
}

int main() { @autoreleasepool {
  // Its window goes and Chrome says nothing: told closed, once.
  Shown("silent", 7, "tab-1");
  NativePopupWindowClosing(8);
  assert(queued.empty());
  NativePopupWindowClosing(7);
  NativePopupWindowClosing(7);
  assert(events.empty());
  RunQueued();
  assert(events.size() == 1 && events[0].first == "tab-1");
  NSDictionary* row = events[0].second;
  assert([row[@"state"] isEqual:@"closed"] && [row[@"token"] isEqual:@"silent"]);
  assert([row[@"extensionId"] isEqual:@(kExtension.c_str())] && [row[@"profile"] isEqual:@"Default"]);
  assert(!extensionPopups.count("silent") && !nativePopupLeases.count("silent"));
  // A word from Chrome after it finds the close already delivered.
  assert(retiredNativePopups.at("silent").closedDelivered);

  // Chrome's own word during the close: nothing is added to it.
  Shown("told", 9, "tab-1");
  NativePopupWindowClosing(9);
  RetireNativeExtensionPopup("told");
  RunQueued();
  assert(events.size() == 1);

  // An internal tab's popup is let go without an event.
  Shown("internal", 11, "tab-2");
  NativePopupWindowClosing(11);
  RunQueued();
  assert(events.size() == 1 && !extensionPopups.count("internal"));
} }
