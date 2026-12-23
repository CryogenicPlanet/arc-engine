// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/browser/webkit_cdm.h"

#include <memory>
#include <optional>
#include <utility>

#include "base/base64.h"
#include "base/functional/bind.h"
#include "base/logging.h"
#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"
#include "media/base/cdm_key_information.h"
#include "media/base/cdm_promise.h"
#include "media/base/content_decryption_module.h"
#include "media/base/eme_constants.h"

namespace compass::webkit {

namespace {

using Exception = media::CdmPromise::Exception;

media::mojom::CdmPromiseResultPtr Result(bool success,
                                         Exception exception,
                                         const std::string& message) {
  auto result = media::mojom::CdmPromiseResult::New();
  result->success = success;
  result->exception = exception;
  result->error_message = message;
  return result;
}

media::mojom::CdmPromiseResultPtr Failure(Exception exception,
                                          const std::string& message) {
  return Result(false, exception, message);
}

// The page's DOMException name as a CDM exception.
Exception ExceptionFor(const std::string& name) {
  if (name == "TypeError") {
    return Exception::TYPE_ERROR;
  }
  if (name == "QuotaExceededError") {
    return Exception::QUOTA_EXCEEDED_ERROR;
  }
  if (name == "NotSupportedError") {
    return Exception::NOT_SUPPORTED_ERROR;
  }
  return Exception::INVALID_STATE_ERROR;
}

media::CdmKeyInformation::KeyStatus KeyStatusFor(const std::string& status) {
  if (status == "usable") {
    return media::CdmKeyInformation::USABLE;
  }
  if (status == "expired") {
    return media::CdmKeyInformation::EXPIRED;
  }
  if (status == "released") {
    return media::CdmKeyInformation::RELEASED;
  }
  if (status == "output-restricted") {
    return media::CdmKeyInformation::OUTPUT_RESTRICTED;
  }
  if (status == "output-downscaled") {
    return media::CdmKeyInformation::OUTPUT_DOWNSCALED;
  }
  if (status == "status-pending") {
    return media::CdmKeyInformation::KEY_STATUS_PENDING;
  }
  if (status == "usable-in-future") {
    return media::CdmKeyInformation::USABLE_IN_FUTURE;
  }
  return media::CdmKeyInformation::INTERNAL_ERROR;
}

std::optional<std::string> InitDataTypeName(media::EmeInitDataType type) {
  switch (type) {
    case media::EmeInitDataType::CENC:
      return "cenc";
    case media::EmeInitDataType::KEYIDS:
      return "keyids";
    case media::EmeInitDataType::WEBM:
      return "webm";
    case media::EmeInitDataType::SINF:
      return "sinf";
    case media::EmeInitDataType::SKD:
      return "skd";
    default:
      return std::nullopt;
  }
}

std::vector<uint8_t> Decode(const std::string* base64) {
  std::optional<std::vector<uint8_t>> bytes =
      base64 ? base::Base64Decode(*base64) : std::nullopt;
  return bytes.value_or(std::vector<uint8_t>());
}

}  // namespace

WebKitCdm::WebKitCdm(
    const base::UnguessableToken& id,
    scoped_refptr<WebKitPlayerPage> page,
    mojo::PendingReceiver<media::mojom::ContentDecryptionModule> receiver,
    base::OnceClosure on_disconnect,
    base::OnceClosure on_failed)
    : id_(id),
      page_(std::move(page)),
      receiver_(this, std::move(receiver)),
      on_failed_(std::move(on_failed)) {
  page_->AddCdm(id_.ToString(), this);
  receiver_.set_disconnect_handler(std::move(on_disconnect));
  // MediaKeys for com.apple.fps in the document's page; its player's video
  // element uses them once the player is attached to this CDM.
  Request(base::DictValue()
              .Set("op", "cdm.init")
              .Set("keySystem", kFairPlayKeySystem),
          base::BindOnce(
              [](base::WeakPtr<WebKitCdm> cdm,
                 media::mojom::CdmPromiseResultPtr result, const std::string&) {
                // The site only hears of it when it uses the keys.
                if (cdm && !result->success && cdm->on_failed_) {
                  LOG(ERROR) << "WebKit player: no MediaKeys: "
                             << result->error_message;
                  std::move(cdm->on_failed_).Run();
                }
              },
              weak_factory_.GetWeakPtr()));
}

WebKitCdm::~WebKitCdm() {
  on_failed_.Reset();
  page_->RemoveCdm(id_.ToString());
  page_->Relay(
      base::DictValue().Set("op", "cdm.drop").Set("cdm", id_.ToString()));
  for (auto& [seq, reply] : requests_) {
    std::move(reply).Run(
        Failure(Exception::INVALID_STATE_ERROR, "The CDM is gone."), "");
  }
}

void WebKitCdm::SetClient(
    mojo::PendingAssociatedRemote<media::mojom::ContentDecryptionModuleClient>
        client) {
  client_.Bind(std::move(client));
}

void WebKitCdm::Request(base::DictValue message, Reply reply) {
  if (page_->is_gone()) {
    std::move(reply).Run(Failure(Exception::INVALID_STATE_ERROR,
                                 "WebKit's web content process ended."),
                         "");
    return;
  }
  int seq = next_request_++;
  requests_[seq] = std::move(reply);
  message.Set("seq", seq);
  message.Set("cdm", id_.ToString());
  page_->Relay(std::move(message));
}

void WebKitCdm::SetServerCertificate(const std::vector<uint8_t>& certificate,
                                     SetServerCertificateCallback callback) {
  Request(base::DictValue()
              .Set("op", "cdm.cert")
              .Set("data", base::Base64Encode(certificate)),
          base::BindOnce(
              [](SetServerCertificateCallback callback,
                 media::mojom::CdmPromiseResultPtr result,
                 const std::string&) { std::move(callback).Run(std::move(result)); },
              std::move(callback)));
}

void WebKitCdm::GetStatusForPolicy(media::HdcpVersion min_hdcp_version,
                                   GetStatusForPolicyCallback callback) {
  // WebKit enforces the license's output rules itself.
  std::move(callback).Run(Result(true, Exception::NOT_SUPPORTED_ERROR, ""),
                          media::CdmKeyInformation::USABLE);
}

void WebKitCdm::CreateSessionAndGenerateRequest(
    media::CdmSessionType session_type,
    media::EmeInitDataType init_data_type,
    const std::vector<uint8_t>& init_data,
    CreateSessionAndGenerateRequestCallback callback) {
  std::optional<std::string> type = InitDataTypeName(init_data_type);
  if (session_type != media::CdmSessionType::kTemporary || !type) {
    std::move(callback).Run(
        Failure(Exception::NOT_SUPPORTED_ERROR,
                "Only temporary sessions with cenc, sinf, skd, keyids or webm "
                "init data are supported."),
        "");
    return;
  }
  Request(base::DictValue()
              .Set("op", "cdm.create")
              .Set("initDataType", *type)
              .Set("data", base::Base64Encode(init_data)),
          base::BindOnce(
              [](base::WeakPtr<WebKitCdm> cdm,
                 CreateSessionAndGenerateRequestCallback callback,
                 media::mojom::CdmPromiseResultPtr result,
                 const std::string& session_id) {
                if (cdm && result->success && !session_id.empty()) {
                  cdm->sessions_.insert(session_id);
                }
                std::move(callback).Run(std::move(result), session_id);
              },
              weak_factory_.GetWeakPtr(), std::move(callback)));
}

void WebKitCdm::LoadSession(media::CdmSessionType session_type,
                            const std::string& session_id,
                            LoadSessionCallback callback) {
  std::move(callback).Run(
      Failure(Exception::NOT_SUPPORTED_ERROR,
              "Persistent sessions are not supported."),
      "");
}

void WebKitCdm::UpdateSession(const std::string& session_id,
                              const std::vector<uint8_t>& response,
                              UpdateSessionCallback callback) {
  Request(base::DictValue()
              .Set("op", "cdm.update")
              .Set("session", session_id)
              .Set("data", base::Base64Encode(response)),
          base::BindOnce(
              [](UpdateSessionCallback callback,
                 media::mojom::CdmPromiseResultPtr result,
                 const std::string&) { std::move(callback).Run(std::move(result)); },
              std::move(callback)));
}

void WebKitCdm::CloseSession(const std::string& session_id,
                             CloseSessionCallback callback) {
  Request(base::DictValue().Set("op", "cdm.close").Set("session", session_id),
          base::BindOnce(
              [](CloseSessionCallback callback,
                 media::mojom::CdmPromiseResultPtr result,
                 const std::string&) { std::move(callback).Run(std::move(result)); },
              std::move(callback)));
}

void WebKitCdm::RemoveSession(const std::string& session_id,
                              RemoveSessionCallback callback) {
  Request(base::DictValue().Set("op", "cdm.remove").Set("session", session_id),
          base::BindOnce(
              [](RemoveSessionCallback callback,
                 media::mojom::CdmPromiseResultPtr result,
                 const std::string&) { std::move(callback).Run(std::move(result)); },
              std::move(callback)));
}

void WebKitCdm::OnPageMessage(const std::string& op,
                              const base::DictValue& message) {
  const std::string* session = message.FindString("session");
  if (op == "cdm.reply") {
    auto it =
        requests_.find(static_cast<int>(message.FindDouble("seq").value_or(-1)));
    if (it == requests_.end()) {
      return;
    }
    Reply reply = std::move(it->second);
    requests_.erase(it);
    const std::string* error = message.FindString("error");
    const std::string* name = message.FindString("name");
    bool ok = message.FindBool("ok").value_or(false);
    std::move(reply).Run(
        Result(ok, ok ? Exception::NOT_SUPPORTED_ERROR
                      : ExceptionFor(name ? *name : ""),
               error ? *error : ""),
        session ? *session : "");
    return;
  }
  if (!client_ || !session) {
    return;
  }
  if (op == "cdm.message") {
    const std::string* type = message.FindString("type");
    media::CdmMessageType message_type = media::CdmMessageType::LICENSE_REQUEST;
    if (type && *type == "license-renewal") {
      message_type = media::CdmMessageType::LICENSE_RENEWAL;
    } else if (type && *type == "license-release") {
      message_type = media::CdmMessageType::LICENSE_RELEASE;
    } else if (type && *type == "individualization-request") {
      message_type = media::CdmMessageType::INDIVIDUALIZATION_REQUEST;
    }
    client_->OnSessionMessage(*session, message_type,
                              Decode(message.FindString("data")));
  } else if (op == "cdm.keys") {
    std::vector<std::unique_ptr<media::CdmKeyInformation>> keys;
    bool has_usable = false;
    if (const base::ListValue* list = message.FindList("keys")) {
      for (const base::Value& entry : *list) {
        if (!entry.is_list() || entry.GetList().size() != 2 ||
            !entry.GetList()[0].is_string() ||
            !entry.GetList()[1].is_string()) {
          continue;
        }
        media::CdmKeyInformation::KeyStatus status =
            KeyStatusFor(entry.GetList()[1].GetString());
        has_usable |= status == media::CdmKeyInformation::USABLE;
        std::vector<uint8_t> key_id = Decode(&entry.GetList()[0].GetString());
        keys.push_back(std::make_unique<media::CdmKeyInformation>(
            key_id, status, 0));
      }
    }
    client_->OnSessionKeysChange(*session, has_usable, std::move(keys));
  } else if (op == "cdm.closed") {
    sessions_.erase(*session);
    client_->OnSessionClosed(*session, media::CdmSessionClosedReason::kClose);
  } else if (op == "cdm.expiration") {
    client_->OnSessionExpirationUpdate(
        *session, message.FindDouble("time").value_or(0) / 1000.0);
  }
}

void WebKitCdm::OnPageGone() {
  for (auto& [seq, reply] : requests_) {
    std::move(reply).Run(Failure(Exception::INVALID_STATE_ERROR,
                                 "WebKit's web content process ended."),
                         "");
  }
  requests_.clear();
  // Their keys went with WebKit: the page's player makes new sessions (in a
  // new page, the document's next).
  std::set<std::string> sessions = std::move(sessions_);
  sessions_.clear();
  if (client_) {
    for (const std::string& session : sessions) {
      client_->OnSessionClosed(session,
                               media::CdmSessionClosedReason::kInternalError);
    }
  }
  if (on_failed_) {
    std::move(on_failed_).Run();
  }
}

}  // namespace compass::webkit
