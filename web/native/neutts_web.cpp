// Browser bridge into libneutts, exported to JavaScript as _nw_*.
//
// Two builds share this file:
//  - multi-threaded (default): calls are queued to one engine thread and
//    answer via Module.onDone/onVoice/onAudio, so the page never blocks.
//    Needs cross-origin isolation (COOP/COEP) for SharedArrayBuffer.
//  - single-threaded (NEUTTS_WEB_SINGLE): calls run inline on the calling
//    thread; synthesis blocks the page but works without COOP/COEP.
//
// Model/voice files are written into the Emscripten FS by the Dart side
// (/model/*.gguf, /voices/*.mtv); neutts-data is embedded at /data.
// Approach follows the community neutts-voice-demo engine bridge.
#include "neutts.h"

#include <emscripten.h>

#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

#ifndef NEUTTS_WEB_SINGLE
#include <condition_variable>
#include <deque>
#include <mutex>
#include <thread>
#endif

namespace {

struct Engine {
    neutts_model * model = nullptr;
    std::map<int, neutts_voice *> voices;
    int next_voice = 1;
    std::atomic<int> stop_before{0};  // speech with a smaller id stops

#ifndef NEUTTS_WEB_SINGLE
    std::mutex mu;
    std::condition_variable cv;
    std::deque<std::function<void()>> jobs;

    void post(std::function<void()> job) {
        {
            std::lock_guard<std::mutex> lock(mu);
            jobs.push_back(std::move(job));
        }
        cv.notify_one();
    }

    [[noreturn]] void run() {
        for (;;) {
            std::function<void()> job;
            {
                std::unique_lock<std::mutex> lock(mu);
                cv.wait(lock, [&] { return !jobs.empty(); });
                job = std::move(jobs.front());
                jobs.pop_front();
            }
            job();
        }
    }
#else
    void post(std::function<void()> job) { job(); }
#endif
};

Engine & engine() {
    static Engine * e = [] {
        Engine * made = new Engine;
#ifndef NEUTTS_WEB_SINGLE
        std::thread([made] { made->run(); }).detach();
#endif
        return made;
    }();
    return *e;
}

void done(int id, int status) {
#ifndef NEUTTS_WEB_SINGLE
    MAIN_THREAD_ASYNC_EM_ASM({ Module.onDone($0, $1); }, id, status);
#else
    EM_ASM({ Module.onDone($0, $1); }, id, status);
#endif
}

void voice_done(int id, int handle_or_neg_status) {
#ifndef NEUTTS_WEB_SINGLE
    MAIN_THREAD_ASYNC_EM_ASM({ Module.onVoice($0, $1); }, id, handle_or_neg_status);
#else
    EM_ASM({ Module.onVoice($0, $1); }, id, handle_or_neg_status);
#endif
}

struct Speech {
    int id;
};

void clone_done(int id, int status, int warnings) {
#ifndef NEUTTS_WEB_SINGLE
    MAIN_THREAD_ASYNC_EM_ASM({ Module.onClone($0, $1, $2); }, id, status, warnings);
#else
    EM_ASM({ Module.onClone($0, $1, $2); }, id, status, warnings);
#endif
}

void on_word(int index, const char * text, double start_s, double end_s, void * user) {
    const int id = static_cast<Speech *>(user)->id;
    // Copy: the text is valid during the call only; JS frees the copy.
    const size_t len = std::strlen(text) + 1;
    char * copy = static_cast<char *>(std::malloc(len));
    if (!copy) return;
    std::memcpy(copy, text, len);
#ifndef NEUTTS_WEB_SINGLE
    MAIN_THREAD_ASYNC_EM_ASM(
        { Module.onWord($0, $1, $2, $3, $4); }, id, index, copy, start_s, end_s);
#else
    EM_ASM({ Module.onWord($0, $1, $2, $3, $4); }, id, index, copy, start_s, end_s);
#endif
}

int on_audio(const float * pcm, size_t n, void * user) {
    const int id = static_cast<Speech *>(user)->id;
    if (id < engine().stop_before.load()) return 0;
    // Copy: JS frees the buffer after reading it from HEAPF32.
    float * copy = static_cast<float *>(std::malloc(n * sizeof(float)));
    if (!copy) return 0;
    std::memcpy(copy, pcm, n * sizeof(float));
#ifndef NEUTTS_WEB_SINGLE
    MAIN_THREAD_ASYNC_EM_ASM({ Module.onAudio($0, $1, $2); }, id, copy, (int)n);
#else
    EM_ASM({ Module.onAudio($0, $1, $2); }, id, copy, (int)n);
#endif
    return 1;
}

}  // namespace

extern "C" {

EMSCRIPTEN_KEEPALIVE const char * nw_version() { return neutts_version(); }

EMSCRIPTEN_KEEPALIVE const char * nw_last_error() { return neutts_last_error(); }

EMSCRIPTEN_KEEPALIVE int nw_supports(const char * language) {
    if (!engine().model) return 0;
    return neutts_supports_language(engine().model, language);
}

// Paths are in the Emscripten FS; data_dir is the embedded /data.
EMSCRIPTEN_KEEPALIVE void nw_open(int id, const char * backbone, const char * decoder) {
    std::string bb = backbone, dec = decoder;
    engine().post([id, bb, dec] {
        neutts_options options = neutts_options_default();
        options.data_dir = "/data";
        options.telemetry = 0;
#ifdef NEUTTS_WEB_SINGLE
        options.n_threads = 1;
#endif
        neutts_model * model = nullptr;
        neutts_status status = neutts_model_open(bb.c_str(), dec.c_str(), &options, &model);
        if (status == NEUTTS_OK) engine().model = model;
        done(id, (int)status);
    });
}

EMSCRIPTEN_KEEPALIVE void nw_voice(int id, const char * path, const char * transcript,
                                   const char * language) {
    std::string p = path, t = transcript, lang = language;
    engine().post([id, p, t, lang] {
        neutts_voice * voice = nullptr;
        neutts_status status =
            neutts_voice_open(engine().model, p.c_str(), t.c_str(), lang.c_str(), &voice);
        if (status != NEUTTS_OK) {
            voice_done(id, -(int)status);
            return;
        }
        int handle = engine().next_voice++;
        engine().voices[handle] = voice;
        voice_done(id, handle);
    });
}

EMSCRIPTEN_KEEPALIVE void nw_voice_close(int handle) {
    engine().post([handle] {
        auto it = engine().voices.find(handle);
        if (it != engine().voices.end()) {
            neutts_voice_close(it->second);
            engine().voices.erase(it);
        }
    });
}

EMSCRIPTEN_KEEPALIVE void nw_speak(int id, int voice_handle, const char * text,
                                   const char * language, int seed) {
    std::string t = text, lang = language;
    engine().post([id, voice_handle, t, lang, seed] {
        auto it = engine().voices.find(voice_handle);
        if (it == engine().voices.end()) {
            done(id, NEUTTS_ERR_INVALID_VOICE);
            return;
        }
        Speech speech{id};
        neutts_status status = neutts_synthesize_stream(
            engine().model, it->second, t.c_str(), lang.c_str(),
            (uint64_t)(uint32_t)seed, on_audio, &speech, nullptr);
        done(id, (int)status);
    });
}

// Like nw_speak, plus Module.onWord(id, index, textPtr, startS, endS)
// for each word as soon as its timings are final.
EMSCRIPTEN_KEEPALIVE void nw_speak_words(int id, int voice_handle, const char * text,
                                         const char * language, int seed) {
    std::string t = text, lang = language;
    engine().post([id, voice_handle, t, lang, seed] {
        auto it = engine().voices.find(voice_handle);
        if (it == engine().voices.end()) {
            done(id, NEUTTS_ERR_INVALID_VOICE);
            return;
        }
        Speech speech{id};
        neutts_status status = neutts_synthesize_stream_words(
            engine().model, it->second, t.c_str(), lang.c_str(),
            (uint64_t)(uint32_t)seed, on_audio, on_word, &speech, nullptr);
        done(id, (int)status);
    });
}

// Clone a voice from a recording: encoder and out .mtv are FS paths,
// samples are mono float32 in WASM memory (copied here, JS may free its
// buffer after the call). Answers via Module.onClone(id, status,
// warnings); Dart then opens the .mtv with nw_voice and can read its
// bytes back from the FS to persist them.
EMSCRIPTEN_KEEPALIVE void nw_clone(int id, const char * encoder_path,
                                   const float * samples, int n_samples,
                                   int sample_rate, const char * transcript,
                                   const char * language, const char * out_path) {
    std::string enc = encoder_path, t = transcript, lang = language, out = out_path;
    std::vector<float> pcm(samples, samples + n_samples);
    engine().post([id, enc, pcm = std::move(pcm), sample_rate, t, lang, out] {
        uint32_t warnings = 0;
        neutts_status status = neutts_voice_create_ex(
            engine().model, enc.c_str(), pcm.data(), pcm.size(), sample_rate,
            t.c_str(), lang.c_str(), out.c_str(), &warnings);
        clone_done(id, (int)status, (int)warnings);
    });
}

// Stop speech with id < the given id (Dart passes the cancelled id + 1
// semantics via stop_before: cancelling stream N sets stop_before = N+1).
EMSCRIPTEN_KEEPALIVE void nw_stop(int id) {
    engine().stop_before.store(id + 1);
}

EMSCRIPTEN_KEEPALIVE void nw_close() {
    engine().post([] {
        for (auto & kv : engine().voices) neutts_voice_close(kv.second);
        engine().voices.clear();
        if (engine().model) {
            neutts_model_close(engine().model);
            engine().model = nullptr;
        }
    });
}

}  // extern "C"
