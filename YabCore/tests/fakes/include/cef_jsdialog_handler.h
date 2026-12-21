#pragma once
#include <memory>
// Enough of CEF for page_questions.inc to hold a page's dialog: the tests
// never open one, they only need the types the registry keeps.
template <class T> using CefRefPtr = std::shared_ptr<T>;
class CefJSDialogCallback {
 public:
  virtual ~CefJSDialogCallback() = default;
};
