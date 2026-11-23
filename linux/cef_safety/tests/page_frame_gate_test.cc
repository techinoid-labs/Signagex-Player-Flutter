#include "../page_frame_gate.h"
#include "../browser_paint_probe.h"
#include <cassert>
int main() {
  signagex::PageFrameGate gate;
  assert(!gate.Ready(1)); // No first-page white paint.
  gate.Begin(1);
  gate.Loaded(1, true);
  assert(gate.Ready(1));
  gate.Begin(1);
  assert(!gate.Ready(1)); // Preserve previous texture through navigation.
  gate.Loaded(1, false);
  assert(!gate.Ready(1)); // Failed documents never replace usable pixels.
  gate.Loaded(2, true);
  assert(gate.Ready(2) && !gate.Ready(1));
  gate.Loaded(1, true);
  assert(gate.Ready(1)); // Recovery resumes normal painting.
  gate.Close(1);
  assert(!gate.Ready(1) && gate.Ready(2));

  signagex::BrowserPaintProbe probes;
  assert(!probes.Request(1, ""));
  assert(!probes.Request(1, std::string(65, 'a')));
  assert(!probes.Request(1, "token-with-page-content"));
  assert(probes.Request(1, "abc-1"));
  assert(probes.Request(2, "def-2"));
  assert(probes.Painted(3).empty()); // Another browser cannot acknowledge it.
  assert(probes.Painted(1) == "abc-1");
  assert(probes.Painted(1).empty()); // Each paint acknowledges at most once.
  assert(probes.Request(2, "def-3")); // Bounded: newest request replaces old one.
  assert(probes.Painted(2) == "def-3");
  assert(probes.Request(1, "abc-2"));
  probes.Clear(1); // Navigation/close cannot acknowledge an old document.
  assert(probes.Painted(1).empty());
}
