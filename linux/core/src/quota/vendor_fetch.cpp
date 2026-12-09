#include "agentspeed/quota/routes/requests.hpp"
#include "agentspeed/quota/vendors/parsers.hpp"
#include "vendor_internal.hpp"

// The request chains: each runs on in the transport's completions and ends by queueing one result.
namespace agentspeed::quota::fetch {

namespace {

using Outcome = Cadence::Outcome;

struct Body {
    std::string text;
    json::Document doc;
};

struct Answer {
    Outcome outcome = Outcome::Failure;
    int status = 0;
    std::shared_ptr<Body> body;  // a 2xx JSON object
    std::optional<std::int64_t> dateMs;
    std::int64_t receivedMs = 0;
    bool noCertificates = false;
};

// 2xx with a JSON object is a success, 401/403 a refusal, anything else (a redirect, the cap, a timeout) a failure.
Answer classify(http::Response response, std::int64_t fallbackMs) {
    Answer answer;
    answer.status = response.status;
    answer.dateMs = response.dateMs;
    answer.receivedMs = response.receivedMs > 0 ? response.receivedMs : fallbackMs;
    if (response.failure != http::Failure::None) {
        answer.noCertificates = response.failure == http::Failure::NoCertificates;
        answer.status = 0;
        return answer;
    }
    if (response.status >= 200 && response.status < 300) {
        auto body = std::make_shared<Body>();
        body->text = std::move(response.body);
        if (body->text.size() <= http::kBodyCap && body->doc.parse(body->text) && body->doc.root().isObject()) {
            answer.outcome = Outcome::Success;
            answer.body = std::move(body);
        }
    } else if (response.status == 401 || response.status == 403) {
        answer.outcome = Outcome::Denied;
    }
    return answer;
}

// Sends one request; a request that breaks NETWORK 9 is never handed to the transport and fails at once.
void ask(const Context& context, http::Request request, std::int64_t fallbackMs, std::function<void(Answer)> next) {
    if (context.inbox.expired()) return;
    if (!http::permitted(request)) {
        next(Answer{});
        return;
    }
    context.transport->send(std::move(request), [inbox = context.inbox, fallbackMs, next = std::move(next)](http::Response response) {
        if (inbox.expired()) return;
        next(classify(std::move(response), fallbackMs));
    });
}

void deliver(const Context& context, VendorService::FetchResult result) {
    auto inbox = context.inbox.lock();
    if (!inbox) return;
    std::function<void()> wake;
    {
        std::lock_guard lock(inbox->mutex);
        inbox->results.push_back(std::move(result));
        wake = inbox->wake;
    }
    if (wake) wake();
}

void finish(VendorService::FetchResult& base, const Answer& answer) {
    base.outcome = answer.outcome;
    base.status = answer.status;
    base.noCertificates = answer.noCertificates;
}

}  // namespace

void single(const Context& context, VendorService::FetchResult base, http::Request request, Parse parse) {
    const auto fallback = base.startedMs;
    ask(context, std::move(request), fallback,
        [context, base = std::move(base), parse = std::move(parse)](Answer answer) mutable {
            finish(base, answer);
            if (answer.outcome == Outcome::Success) {
                if (auto windows = parse(answer.body->doc.root(), answer.receivedMs)) {
                    base.windows = std::move(*windows);
                    base.observedMs = answer.dateMs.value_or(answer.receivedMs);
                } else {
                    base.outcome = Outcome::Failure;
                }
            }
            deliver(context, std::move(base));
        });
}

}  // namespace agentspeed::quota::fetch
