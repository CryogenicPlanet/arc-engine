// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYER_PAGE_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYER_PAGE_H_

#include <stdint.h>

#include <map>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "base/containers/span.h"
#include "base/memory/raw_ptr.h"
#include "base/memory/ref_counted.h"
#include "base/memory/weak_ptr.h"
#include "base/values.h"

namespace compass::webkit {

// One WKWebView in a hidden window, playing webkit_player.html
//: one video
// element, and the MediaKeys of a document's FairPlay CDMs. Its layer is the
// root of a CAContext the GPU process shows in the page's video hole. Shared
// by a document's CDMs and its player. UI thread only.
class WebKitPlayerPage : public base::RefCounted<WebKitPlayerPage> {
 public:
  // Hears the page's messages: the player gets everything but the "cdm."
  // ones, which go to the CDM they name.
  class Client {
   public:
    virtual void OnPageMessage(const std::string& op,
                               const base::DictValue& message) = 0;
    // WebKit's web content process ended: the page is gone for good.
    virtual void OnPageGone() = 0;

   protected:
    virtual ~Client() = default;
  };

  // Null if WebKit or the private API it needs isn't there. With
  // `data_store_id` (a UUID string), the page keeps a persistent WebKit
  // data store under it: FairPlay's device identity lives there, and a
  // fresh one counts as a new device to a service's limit (Apple TV+'s is 6),
  // so each Compass profile keeps one. Without it (Incognito), nothing is
  // kept.
  static scoped_refptr<WebKitPlayerPage> Create(
      const std::optional<std::string>& data_store_id);

  WebKitPlayerPage(const WebKitPlayerPage&) = delete;
  WebKitPlayerPage& operator=(const WebKitPlayerPage&) = delete;

  // The CAContext that shows the page.
  uint32_t ca_context_id() const;

  void set_player(Client* player) { player_ = player; }
  Client* player() const { return player_; }
  // `id` is the CDM's id as its messages carry it.
  void AddCdm(const std::string& id, Client* cdm) { cdms_[id] = cdm; }
  void RemoveCdm(const std::string& id) { cdms_.erase(id); }

  // Calls relay(m) in the page, once it's loaded; calls made before wait.
  // Nothing after the page is gone.
  void Relay(base::DictValue message);

  // Whether WebKit's web content process ended (crashed or was killed): the
  // page, its MediaKeys and video are gone for good, and its document makes
  // a new one for the next player or CDM.
  bool is_gone() const { return gone_; }


  // Keeps `data` for the page to fetch (an append's bytes); returns its
  // chunk number.
  int AddChunk(base::span<const uint8_t> data);

  // Empties the page's video element for the next player. What the page still
  // says for the one before is dropped.
  void Reset();

  // From the Objective-C side.
  void OnMessage(const std::string& op, const base::DictValue& message);
  void OnLoaded();
  void OnGone();

  struct Platform;

 private:
  friend class base::RefCounted<WebKitPlayerPage>;
  WebKitPlayerPage();
  ~WebKitPlayerPage();
  bool Init(const std::optional<std::string>& data_store_id);

  std::unique_ptr<Platform> platform_;
  raw_ptr<Client> player_ = nullptr;
  std::map<std::string, raw_ptr<Client>> cdms_;
  int generation_ = 0;
  bool loaded_ = false;
  bool gone_ = false;
  std::vector<base::DictValue> pending_;

  base::WeakPtrFactory<WebKitPlayerPage> weak_factory_{this};
};

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYER_PAGE_H_
