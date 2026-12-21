// Sage RVC voice-conversion worker (native C++, no Python).
// Protocol over stdin/stdout:
//   in:  "<input.wav>\t<output.wav>\n"
//   out: "READY\n" once at startup, then "OK\n" or "ERR <msg>\n" per request.
//
// Models in SAGE_ONNX_DIR: hubert.onnx, sage_gen.onnx, meta.json.
// Env: SAGE_ORT_PROVIDER (cpu | rocm | migraphx), SAGE_ORT_THREADS,
//      SAGE_ORT_LEAN (arena | 1 | pattern | 0).

#include <onnxruntime_cxx_api.h>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <iterator>
#include <memory>
#include <regex>
#include <stdexcept>
#include <string>
#include <unistd.h>
#include <malloc.h>
#include <vector>

namespace {

constexpr double kPi = 3.14159265358979323846;

uint16_t rd16(const uint8_t* p) {
  return (uint16_t)(p[0] | (p[1] << 8));
}

uint32_t rd32(const uint8_t* p) {
  return (uint32_t)(p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24));
}

void wr16(std::ofstream& f, uint16_t v) {
  char b[2] = {(char)(v & 0xff), (char)((v >> 8) & 0xff)};
  f.write(b, 2);
}

void wr32(std::ofstream& f, uint32_t v) {
  char b[4] = {(char)(v & 0xff), (char)((v >> 8) & 0xff),
               (char)((v >> 16) & 0xff), (char)((v >> 24) & 0xff)};
  f.write(b, 4);
}

std::string read_text(const std::string& path) {
  std::ifstream f(path);
  if (!f) throw std::runtime_error("cannot open " + path);
  return std::string((std::istreambuf_iterator<char>(f)),
                     std::istreambuf_iterator<char>());
}

int read_tgt_sr(const std::string& meta) {
  std::regex re("\"tgt_sr\"\\s*:\\s*([0-9]+)");
  std::smatch m;
  if (!std::regex_search(meta, m, re)) return -1;
  return std::stoi(m[1].str());
}

struct Wav {
  int sr = 16000;
  std::vector<float> samples;  // mono
};

bool read_wav(const std::string& path, Wav& out, std::string& err) {
  std::ifstream f(path, std::ios::binary);
  if (!f) {
    err = "cannot open input wav";
    return false;
  }
  std::vector<uint8_t> buf((std::istreambuf_iterator<char>(f)),
                           std::istreambuf_iterator<char>());
  if (buf.size() < 12 || std::memcmp(buf.data(), "RIFF", 4) != 0 ||
      std::memcmp(buf.data() + 8, "WAVE", 4) != 0) {
    err = "not a RIFF/WAVE file";
    return false;
  }

  int fmt = 0, channels = 1, sr = 16000, bits = 16;
  size_t data_off = 0, data_len = 0;
  size_t pos = 12;
  while (pos + 8 <= buf.size()) {
    const uint8_t* id = buf.data() + pos;
    uint32_t sz = rd32(buf.data() + pos + 4);
    size_t body = pos + 8;
    if (std::memcmp(id, "fmt ", 4) == 0 && sz >= 16 && body + 16 <= buf.size()) {
      fmt = rd16(buf.data() + body);
      channels = rd16(buf.data() + body + 2);
      sr = (int)rd32(buf.data() + body + 4);
      bits = rd16(buf.data() + body + 14);
    } else if (std::memcmp(id, "data", 4) == 0) {
      data_off = body;
      data_len = std::min<size_t>(sz, buf.size() - body);
      break;
    }
    pos = body + sz + (sz & 1u);
  }
  if (data_off == 0 || channels < 1) {
    err = "wav missing fmt/data chunk";
    return false;
  }
  if ((fmt != 1 && fmt != 3) || (fmt == 1 && bits != 16 && bits != 24 && bits != 32) ||
      (fmt == 3 && bits != 32 && bits != 64)) {
    err = "unsupported wav format";
    return false;
  }

  const int bytes = bits / 8;
  const size_t frame_bytes = (size_t)bytes * (size_t)channels;
  if (frame_bytes == 0) {
    err = "bad wav frame size";
    return false;
  }
  const size_t frames = data_len / frame_bytes;
  std::vector<float> mono(frames, 0.0f);
  const uint8_t* p = buf.data() + data_off;

  auto sample_at = [&](const uint8_t* q) -> float {
    if (fmt == 3) {
      if (bits == 32) {
        float v;
        std::memcpy(&v, q, 4);
        return v;
      }
      double v;
      std::memcpy(&v, q, 8);
      return (float)v;
    }
    if (bits == 16) {
      int16_t v = (int16_t)rd16(q);
      return (float)v / 32768.0f;
    }
    if (bits == 24) {
      int32_t v = (int32_t)((uint32_t)q[0] | ((uint32_t)q[1] << 8) |
                            ((uint32_t)q[2] << 16));
      if (v & 0x800000) v |= ~0xffffff;
      return (float)v / 8388608.0f;
    }
    int32_t v;
    std::memcpy(&v, q, 4);
    return (float)((double)v / 2147483648.0);
  };

  for (size_t i = 0; i < frames; ++i) {
    const uint8_t* q = p + i * frame_bytes;
    double sum = 0.0;
    for (int c = 0; c < channels; ++c) sum += sample_at(q + (size_t)c * bytes);
    mono[i] = (float)(sum / channels);
  }

  out.sr = sr;
  if (sr == 16000) {
    out.samples = std::move(mono);
  } else {
    // Linear resample to 16 kHz (ffmpeg normally already sends 16 kHz mono).
    const double ratio = 16000.0 / (double)sr;
    const size_t n = (size_t)std::llround((double)mono.size() * ratio);
    out.samples.resize(n);
    for (size_t i = 0; i < n; ++i) {
      double sp = (double)i / ratio;
      size_t i0 = (size_t)sp;
      double frac = sp - (double)i0;
      if (i0 >= mono.size()) {
        out.samples[i] = 0.0f;
      } else {
        float a = mono[i0];
        float b = (i0 + 1 < mono.size()) ? mono[i0 + 1] : a;
        out.samples[i] = (float)(a + (b - a) * frac);
      }
    }
    out.sr = 16000;
  }
  return true;
}

bool write_wav_pcm16(const std::string& path, const std::vector<float>& s, int sr,
                     std::string& err) {
  std::ofstream f(path, std::ios::binary);
  if (!f) {
    err = "cannot open output wav";
    return false;
  }
  const uint32_t data_bytes = (uint32_t)(s.size() * 2);
  f.write("RIFF", 4);
  wr32(f, 36 + data_bytes);
  f.write("WAVE", 4);
  f.write("fmt ", 4);
  wr32(f, 16);
  wr16(f, 1);                      // PCM
  wr16(f, 1);                      // mono
  wr32(f, (uint32_t)sr);
  wr32(f, (uint32_t)(sr * 2));     // byte rate
  wr16(f, 2);                      // block align
  wr16(f, 16);                     // bits per sample
  f.write("data", 4);
  wr32(f, data_bytes);
  for (float v : s) {
    if (!std::isfinite(v)) v = 0.0f;
    v = std::clamp(v, -1.0f, 1.0f);
    int32_t q = (int32_t)std::lrint(v * 32767.0f);
    q = std::clamp(q, -32768, 32767);
    int16_t pcm = (int16_t)q;
    char b[2] = {(char)(pcm & 0xff), (char)((pcm >> 8) & 0xff)};
    f.write(b, 2);
  }
  if (!f) {
    err = "failed writing output wav";
    return false;
  }
  return true;
}

void fft(std::vector<double>& re, std::vector<double>& im, bool inverse) {
  const int n = (int)re.size();
  for (int i = 1, j = 0; i < n; ++i) {
    int bit = n >> 1;
    for (; j & bit; bit >>= 1) j ^= bit;
    j ^= bit;
    if (i < j) {
      std::swap(re[(size_t)i], re[(size_t)j]);
      std::swap(im[(size_t)i], im[(size_t)j]);
    }
  }
  for (int len = 2; len <= n; len <<= 1) {
    double ang = 2.0 * kPi / (double)len * (inverse ? 1.0 : -1.0);
    double wlen_r = std::cos(ang), wlen_i = std::sin(ang);
    for (int i = 0; i < n; i += len) {
      double wr = 1.0, wi = 0.0;
      for (int j = 0; j < len / 2; ++j) {
        double ur = re[(size_t)(i + j)], ui = im[(size_t)(i + j)];
        double vr = re[(size_t)(i + j + len / 2)] * wr -
                    im[(size_t)(i + j + len / 2)] * wi;
        double vi = re[(size_t)(i + j + len / 2)] * wi +
                    im[(size_t)(i + j + len / 2)] * wr;
        re[(size_t)(i + j)] = ur + vr;
        im[(size_t)(i + j)] = ui + vi;
        re[(size_t)(i + j + len / 2)] = ur - vr;
        im[(size_t)(i + j + len / 2)] = ui - vi;
        double nwr = wr * wlen_r - wi * wlen_i;
        wi = wr * wlen_i + wi * wlen_r;
        wr = nwr;
      }
    }
  }
  if (inverse) {
    for (int i = 0; i < n; ++i) {
      re[(size_t)i] /= (double)n;
      im[(size_t)i] /= (double)n;
    }
  }
}

// Autocorrelation pitch tracker (Praat-like framing: 60 ms window, 10 ms step,
// 50..1100 Hz). Uses FFT autocorrelation. Returns one F0 value per 10 ms frame;
// 0 means unvoiced.
std::vector<float> compute_f0(const std::vector<float>& x, int sr) {
  const int step = sr / 100;
  const int win = (int)std::llround(3.0 / 50.0 * sr);
  const int half = win / 2;
  const int n_frames = std::max(1, (int)(x.size() / (size_t)step));
  std::vector<float> f0((size_t)n_frames, 0.0f);

  float peak_all = 0.0f;
  for (float v : x) peak_all = std::max(peak_all, std::fabs(v));
  if (peak_all <= 0.0f) return f0;
  const float silence = 0.03f * peak_all;

  std::vector<float> window((size_t)win);
  for (int i = 0; i < win; ++i) {
    window[i] = (float)(0.5 * (1.0 - std::cos(2.0 * kPi * i / (win - 1))));
  }
  const int lag_min = std::max(1, (int)std::llround(sr / 1100.0));
  const int lag_max = std::max(lag_min + 1, (int)std::llround(sr / 50.0));
  std::vector<double> rho((size_t)lag_max + 2, 0.0);
  std::vector<double> frame((size_t)win);
  std::vector<double> prefix((size_t)win + 1);

  int fft_n = 1;
  while (fft_n < 2 * win) fft_n <<= 1;
  std::vector<double> re((size_t)fft_n), im((size_t)fft_n);

  for (int fi = 0; fi < n_frames; ++fi) {
    long center = (long)fi * step + step / 2;
    long start = center - half;
    double frame_peak = 0.0;
    double mean = 0.0;
    for (int i = 0; i < win; ++i) {
      long idx = start + i;
      double v = (idx >= 0 && idx < (long)x.size()) ? (double)x[(size_t)idx] : 0.0;
      frame[i] = v;
      mean += v;
      frame_peak = std::max(frame_peak, std::fabs(v));
    }
    if (frame_peak < (double)silence) continue;
    mean /= win;
    double e0 = 0.0;
    for (int i = 0; i < win; ++i) {
      frame[i] = (frame[i] - mean) * window[i];
      e0 += frame[i] * frame[i];
    }
    if (e0 <= 1e-12) continue;

    // FFT autocorrelation of the zero-padded windowed frame.
    std::fill(re.begin(), re.end(), 0.0);
    std::fill(im.begin(), im.end(), 0.0);
    prefix[0] = 0.0;
    for (int i = 0; i < win; ++i) {
      re[(size_t)i] = frame[i];
      prefix[(size_t)i + 1] = prefix[(size_t)i] + frame[i] * frame[i];
    }
    fft(re, im, false);
    for (int i = 0; i < fft_n; ++i) {
      double p = re[(size_t)i] * re[(size_t)i] + im[(size_t)i] * im[(size_t)i];
      re[(size_t)i] = p;
      im[(size_t)i] = 0.0;
    }
    fft(re, im, true);
    const double total_e = prefix[(size_t)win];
    for (int lag = lag_min - 1; lag <= lag_max + 1; ++lag) {
      if (lag <= 0 || lag >= win) {
        rho[(size_t)lag] = 0.0;
        continue;
      }
      double ep = prefix[(size_t)(win - lag)];
      double el = total_e - prefix[(size_t)lag];
      double den = std::sqrt(ep * el);
      rho[(size_t)lag] = den > 1e-12 ? re[(size_t)lag] / den : 0.0;
    }

    double best = 0.0;
    int best_lag = -1;
    for (int lag = lag_min; lag <= lag_max; ++lag) {
      if (rho[(size_t)lag] > best) {
        best = rho[(size_t)lag];
        best_lag = lag;
      }
    }
    if (best_lag < 0 || best < 0.6) continue;

    // Prefer the shortest strong local peak to avoid picking half the pitch.
    int chosen = best_lag;
    for (int lag = lag_min; lag <= lag_max; ++lag) {
      if (rho[(size_t)lag] >= 0.9 * best &&
          rho[(size_t)lag] >= rho[(size_t)lag - 1] &&
          rho[(size_t)lag] >= rho[(size_t)lag + 1]) {
        chosen = lag;
        break;
      }
    }

    double y0 = rho[(size_t)chosen - 1];
    double y1 = rho[(size_t)chosen];
    double y2 = rho[(size_t)chosen + 1];
    double denom = y0 - 2.0 * y1 + y2;
    double delta = std::fabs(denom) > 1e-12 ? 0.5 * (y0 - y2) / denom : 0.0;
    delta = std::clamp(delta, -0.5, 0.5);
    double lagf = (double)chosen + delta;
    if (lagf <= 0.0) continue;
    f0[(size_t)fi] = (float)((double)sr / lagf);
  }
  return f0;
}

std::string env_or(const char* name, const std::string& fallback) {
  const char* v = std::getenv(name);
  return (v && *v) ? std::string(v) : fallback;
}

class Engine {
 public:
  Engine(const std::string& dir, Ort::SessionOptions& so)
      : env_(ORT_LOGGING_LEVEL_WARNING, "sage-rvc"),
        hub_(env_, (dir + "/hubert.onnx").c_str(), so),
        gen_(env_, (dir + "/sage_gen.onnx").c_str(), so),
        tgt_sr_(read_tgt_sr(read_text(dir + "/meta.json"))) {
    if (tgt_sr_ <= 0) throw std::runtime_error("meta.json has no tgt_sr");

    Ort::AllocatorWithDefaultOptions alloc;
    hub_in_ = hub_.GetInputNameAllocated(0, alloc).get();
    hub_out_ = hub_.GetOutputNameAllocated(0, alloc).get();
    gen_out_ = gen_.GetOutputNameAllocated(0, alloc).get();
  }

  void convert(const std::string& src, const std::string& dst) {
    Wav w;
    std::string err;
    if (!read_wav(src, w, err)) throw std::runtime_error(err);
    if (w.samples.empty()) throw std::runtime_error("empty input audio");

    Ort::MemoryInfo mem =
        Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);

    std::vector<int64_t> src_shape{1, (int64_t)w.samples.size()};
    Ort::Value src_tensor = Ort::Value::CreateTensor<float>(
        mem, w.samples.data(), w.samples.size(), src_shape.data(),
        src_shape.size());

    auto t0 = std::chrono::steady_clock::now();
    const char* hub_in_names[] = {hub_in_.c_str()};
    const char* hub_out_names[] = {hub_out_.c_str()};
    auto hub_outputs =
        hub_.Run(Ort::RunOptions{nullptr}, hub_in_names, &src_tensor, 1,
                 hub_out_names, 1);

    auto hub_info = hub_outputs[0].GetTensorTypeAndShapeInfo();
    auto hub_shape = hub_info.GetShape();
    if (hub_shape.size() != 3) throw std::runtime_error("unexpected hubert output rank");
    const int64_t frames = hub_shape[1];
    const int64_t dim = hub_shape[2];
    if (frames <= 0 || dim <= 0) throw std::runtime_error("empty hubert output");
    const float* hub_data = hub_outputs[0].GetTensorMutableData<float>();

    // np.repeat(feats, 2, axis=1)
    const int64_t rep_frames = frames * 2;
    std::vector<float> feats2((size_t)(rep_frames * dim));
    for (int64_t t = 0; t < frames; ++t) {
      const float* row = hub_data + (size_t)(t * dim);
      std::memcpy(&feats2[(size_t)((2 * t) * dim)], row,
                  (size_t)dim * sizeof(float));
      std::memcpy(&feats2[(size_t)((2 * t + 1) * dim)], row,
                  (size_t)dim * sizeof(float));
    }

    auto t1 = std::chrono::steady_clock::now();
    std::vector<float> f0 = compute_f0(w.samples, 16000);
    auto t2 = std::chrono::steady_clock::now();
    const int64_t n = std::min<int64_t>(rep_frames, (int64_t)f0.size());
    if (n <= 0) throw std::runtime_error("no pitch frames");

    std::vector<float> phone((size_t)(n * dim));
    std::memcpy(phone.data(), feats2.data(),
                (size_t)(n * dim) * sizeof(float));

    const double mmin = 1127.0 * std::log(1.0 + 50.0 / 700.0);
    const double mmax = 1127.0 * std::log(1.0 + 1100.0 / 700.0);
    std::vector<int64_t> coarse((size_t)n);
    std::vector<float> pitchf((size_t)n);
    for (int64_t i = 0; i < n; ++i) {
      float hz = f0[(size_t)i];
      double mel = 1127.0 * std::log(1.0 + (double)hz / 700.0);
      if (mel > 0.0) {
        mel = (mel - mmin) * 254.0 / (mmax - mmin) + 1.0;
      }
      double clipped = std::clamp(mel, 1.0, 255.0);
      coarse[(size_t)i] = (int64_t)std::llround(clipped);
      pitchf[(size_t)i] = hz;
    }

    int64_t lengths_val = n;
    int64_t sid_val = 0;

    std::vector<int64_t> phone_shape{1, n, dim};
    std::vector<int64_t> lengths_shape{1};
    std::vector<int64_t> pitch_shape{1, n};
    std::vector<int64_t> sid_shape{1};

    std::vector<Ort::Value> inputs;
    inputs.reserve(5);
    inputs.push_back(Ort::Value::CreateTensor<float>(
        mem, phone.data(), phone.size(), phone_shape.data(), phone_shape.size()));
    inputs.push_back(Ort::Value::CreateTensor<int64_t>(
        mem, &lengths_val, 1, lengths_shape.data(), lengths_shape.size()));
    inputs.push_back(Ort::Value::CreateTensor<int64_t>(
        mem, coarse.data(), coarse.size(), pitch_shape.data(), pitch_shape.size()));
    inputs.push_back(Ort::Value::CreateTensor<float>(
        mem, pitchf.data(), pitchf.size(), pitch_shape.data(), pitch_shape.size()));
    inputs.push_back(Ort::Value::CreateTensor<int64_t>(
        mem, &sid_val, 1, sid_shape.data(), sid_shape.size()));

    const char* gen_in_names[] = {"phone", "lengths", "pitch", "pitchf", "sid"};
    const char* gen_out_names[] = {gen_out_.c_str()};
    auto gen_outputs =
        gen_.Run(Ort::RunOptions{nullptr}, gen_in_names, inputs.data(), 5,
                 gen_out_names, 1);

    auto t3 = std::chrono::steady_clock::now();
    auto out_info = gen_outputs[0].GetTensorTypeAndShapeInfo();
    if (out_info.GetElementType() != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
      throw std::runtime_error("generator output is not float32");
    }
    const size_t count = out_info.GetElementCount();
    const float* out_data = gen_outputs[0].GetTensorMutableData<float>();
    std::vector<float> audio(out_data, out_data + count);

    if (!write_wav_pcm16(dst, audio, (int)tgt_sr_, err)) {
      throw std::runtime_error(err);
    }
    auto t4 = std::chrono::steady_clock::now();
    auto ms = [](auto a, auto b) {
      return std::chrono::duration<double>(b - a).count();
    };
    std::cerr << "[Worker timing] hubert=" << ms(t0, t1) << "s pitch=" << ms(t1, t2)
              << "s gen=" << ms(t2, t3) << "s wav=" << ms(t3, t4)
              << "s\n";
  }

 private:
  Ort::Env env_;
  Ort::Session hub_;
  Ort::Session gen_;
  int tgt_sr_ = 0;
  std::string hub_in_;
  std::string hub_out_;
  std::string gen_out_;
};

}  // namespace

int main() {
  // Keep the protocol channel clean: library stdout goes to stderr.
  int proto_fd = dup(STDOUT_FILENO);
  dup2(STDERR_FILENO, STDOUT_FILENO);
  FILE* proto = fdopen(proto_fd, "w");
  if (!proto) return 1;
  setvbuf(proto, nullptr, _IOLBF, 0);
  auto send = [&](const std::string& s) {
    std::fprintf(proto, "%s\n", s.c_str());
    std::fflush(proto);
  };

  try {
    std::string dir = env_or("SAGE_ONNX_DIR", "");
    if (dir.empty()) throw std::runtime_error("SAGE_ONNX_DIR not set");

    Ort::SessionOptions so;
    int threads = std::atoi(env_or("SAGE_ORT_THREADS", "4").c_str());
    if (threads < 1) threads = 1;
    so.SetIntraOpNumThreads(threads);
    so.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_ALL);
    std::string lean = env_or("SAGE_ORT_LEAN", "0");
    if (lean == "1") {
      so.DisableCpuMemArena();
      so.DisableMemPattern();
    } else if (lean == "arena") {
      so.DisableCpuMemArena();
    } else if (lean == "pattern") {
      so.DisableMemPattern();
    }

    std::string prov = env_or("SAGE_ORT_PROVIDER", "cpu");
    std::transform(prov.begin(), prov.end(), prov.begin(),
                   [](unsigned char c) { return (char)std::tolower(c); });
    if (prov == "rocm") {
      try {
        OrtROCMProviderOptions o{};
        so.AppendExecutionProvider_ROCM(o);
        std::cerr << "[Worker] GPU provider: ROCm\n";
      } catch (const std::exception& e) {
        std::cerr << "[Worker] ROCm provider failed (" << e.what()
                  << "), falling back to CPU\n";
      }
    } else if (prov == "migraphx") {
      try {
        OrtMIGraphXProviderOptions o{};
        so.AppendExecutionProvider_MIGraphX(o);
        std::cerr << "[Worker] GPU provider: MIGraphX\n";
      } catch (const std::exception& e) {
        std::cerr << "[Worker] MIGraphX provider failed (" << e.what()
                  << "), falling back to CPU\n";
      }
    } else if (prov != "cpu") {
      std::cerr << "[Worker] unknown provider '" << prov
                << "', using CPU\n";
    }

    Engine engine(dir, so);
    malloc_trim(0);
    send("READY");

    std::string line;
    while (std::getline(std::cin, line)) {
      if (!line.empty() && line.back() == '\r') line.pop_back();
      if (line.empty()) continue;
      const auto tab = line.find('\t');
      try {
        if (tab == std::string::npos) throw std::runtime_error("bad request");
        std::string src = line.substr(0, tab);
        std::string dst = line.substr(tab + 1);
        engine.convert(src, dst);
        malloc_trim(0);
        send("OK");
      } catch (const std::exception& e) {
        send(std::string("ERR ") + e.what());
      }
    }
  } catch (const std::exception& e) {
    std::cerr << "[Worker Error] " << e.what() << "\n";
    send(std::string("ERR ") + e.what());
    return 1;
  }
  return 0;
}
