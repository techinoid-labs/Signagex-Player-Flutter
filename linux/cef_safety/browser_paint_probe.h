#pragma once
#include <string>
#include <unordered_map>

namespace signagex {
// CEF UI-thread owned, one outstanding request per browser. Tokens contain
// no URL or page content. A JS response alone never proves a paint occurred.
class BrowserPaintProbe {
 public:
  bool Request(int browser, const std::string& token) {
    if (token.empty() || token.size() > 64) return false;
    for (char c : token) {
      if (!((c >= 'a' && c <= 'f') || (c >= '0' && c <= '9') || c == '-'))
        return false;
    }
    pending_[browser] = token;
    return true;
  }
  std::string Painted(int browser) {
    const auto it = pending_.find(browser);
    if (it == pending_.end()) return {};
    const auto token = it->second;
    pending_.erase(it);
    return token;
  }
  void Clear(int browser) { pending_.erase(browser); }
 private:
  std::unordered_map<int, std::string> pending_;
};
}
