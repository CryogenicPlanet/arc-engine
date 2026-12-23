// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_CDM_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_CDM_H_

#include <stdint.h>

#include <map>
#include <set>
#include <string>
#include <vector>

#include "base/functional/callback.h"
#include "base/memory/scoped_refptr.h"
#include "base/memory/weak_ptr.h"
#include "base/unguessable_token.h"
#include "base/values.h"
#include "arc/third_party/compass/media/webkit/browser/webkit_player_page.h"
#include "media/mojo/mojom/content_decryption_module.mojom.h"
#include "mojo/public/cpp/bindings/associated_remote.h"
#include "mojo/public/cpp/bindings/receiver.h"

namespace compass::webkit {

// A FairPlay (com.apple.fps) CDM for the renderer's media::MojoCdm
//: MediaKeys in its
// document's WebKitPlayerPage, where the document's player plays too and
// can switch between its CDMs, as an element switches MediaKeys. The page's
// sessions do the work; this passes the page's requests and answers along.
// UI thread only.
class WebKitCdm : public media::mojom::ContentDecryptionModule,
                  public WebKitPlayerPage::Client {
 public:
  WebKitCdm(const base::UnguessableToken& id,
            scoped_refptr<WebKitPlayerPage> page,
            mojo::PendingReceiver<media::mojom::ContentDecryptionModule>
                receiver,
            base::OnceClosure on_disconnect,
            // No MediaKeys could be made, or WebKit's process ended.
            base::OnceClosure on_failed);
  WebKitCdm(const WebKitCdm&) = delete;
  WebKitCdm& operator=(const WebKitCdm&) = delete;
  ~WebKitCdm() override;

  const base::UnguessableToken& id() const { return id_; }
  const scoped_refptr<WebKitPlayerPage>& page() const { return page_; }

  // media::mojom::ContentDecryptionModule:
  void SetClient(
      mojo::PendingAssociatedRemote<media::mojom::ContentDecryptionModuleClient>
          client) override;
  void SetServerCertificate(const std::vector<uint8_t>& certificate,
                            SetServerCertificateCallback callback) override;
  void GetStatusForPolicy(media::HdcpVersion min_hdcp_version,
                          GetStatusForPolicyCallback callback) override;
  void CreateSessionAndGenerateRequest(
      media::CdmSessionType session_type,
      media::EmeInitDataType init_data_type,
      const std::vector<uint8_t>& init_data,
      CreateSessionAndGenerateRequestCallback callback) override;
  void LoadSession(media::CdmSessionType session_type,
                   const std::string& session_id,
                   LoadSessionCallback callback) override;
  void UpdateSession(const std::string& session_id,
                     const std::vector<uint8_t>& response,
                     UpdateSessionCallback callback) override;
  void CloseSession(const std::string& session_id,
                    CloseSessionCallback callback) override;
  void RemoveSession(const std::string& session_id,
                     RemoveSessionCallback callback) override;

  // WebKitPlayerPage::Client:
  void OnPageMessage(const std::string& op,
                     const base::DictValue& message) override;
  void OnPageGone() override;

 private:
  // The page's answer to request `seq`: whether it succeeded, its error,
  // and the session id it made, if any.
  using Reply = base::OnceCallback<void(media::mojom::CdmPromiseResultPtr,
                                        const std::string& session_id)>;

  // Sends request `message` (an "op" and its arguments) and calls `reply`
  // with the page's answer.
  void Request(base::DictValue message, Reply reply);

  const base::UnguessableToken id_;
  scoped_refptr<WebKitPlayerPage> page_;
  mojo::Receiver<media::mojom::ContentDecryptionModule> receiver_;
  base::OnceClosure on_failed_;
  mojo::AssociatedRemote<media::mojom::ContentDecryptionModuleClient> client_;

  int next_request_ = 0;
  std::map<int, Reply> requests_;
  // The sessions the page made and hasn't closed.
  std::set<std::string> sessions_;

  base::WeakPtrFactory<WebKitCdm> weak_factory_{this};
};

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_CDM_H_
