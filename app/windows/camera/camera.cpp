// Pictures from a webcam, through Media Foundation. The Dart side is lib/camera_windows.dart, which calls everything for
// one camera from the same thread.

#include <windows.h>

#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <wrl/client.h>

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

using Microsoft::WRL::ComPtr;

namespace {

constexpr DWORD kVideo = static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM);

// Media Foundation, for as long as this lives.
class Runtime {
 public:
  Runtime() : com_(CoInitializeEx(nullptr, COINIT_MULTITHREADED)), result_(MFStartup(MF_VERSION, MFSTARTUP_LITE)) {}
  ~Runtime() {
    if (SUCCEEDED(result_)) MFShutdown();
    if (SUCCEEDED(com_)) CoUninitialize();
  }
  Runtime(const Runtime&) = delete;
  Runtime& operator=(const Runtime&) = delete;

  HRESULT result() const { return result_; }

 private:
  HRESULT com_;
  HRESULT result_;
};

// Takes the pictures, which arrive on threads of the system.
class Inbox : public IMFSourceReaderCallback {
 public:
  STDMETHODIMP QueryInterface(REFIID id, void** result) override {
    if (result == nullptr) return E_POINTER;
    if (id != __uuidof(IUnknown) && id != __uuidof(IMFSourceReaderCallback)) {
      *result = nullptr;
      return E_NOINTERFACE;
    }
    *result = static_cast<IMFSourceReaderCallback*>(this);
    AddRef();
    return S_OK;
  }
  STDMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&references_); }
  STDMETHODIMP_(ULONG) Release() override {
    const ULONG left = InterlockedDecrement(&references_);
    if (left == 0) delete this;
    return left;
  }

  STDMETHODIMP OnReadSample(HRESULT status, DWORD, DWORD flags, LONGLONG, IMFSample* sample) override {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      status_ = status;
      flags_ = flags;
      sample_ = sample;
      arrived_ = true;
    }
    changed_.notify_all();
    return S_OK;
  }
  STDMETHODIMP OnFlush(DWORD) override { return S_OK; }
  STDMETHODIMP OnEvent(DWORD, IMFMediaEvent*) override { return S_OK; }

  // False if nothing arrives in time. The sample can be empty even without an error.
  bool Take(HRESULT* status, DWORD* flags, ComPtr<IMFSample>* sample) {
    std::unique_lock<std::mutex> lock(mutex_);
    if (!changed_.wait_for(lock, std::chrono::milliseconds(200), [this] { return arrived_; })) return false;
    arrived_ = false;
    *status = status_;
    *flags = flags_;
    *sample = std::move(sample_);
    return true;
  }

 private:
  virtual ~Inbox() = default;

  volatile long references_ = 1;
  std::mutex mutex_;
  std::condition_variable changed_;
  bool arrived_ = false;
  HRESULT status_ = S_OK;
  DWORD flags_ = 0;
  ComPtr<IMFSample> sample_;
};

struct Camera {
  ~Camera() {
    reader.Reset();
    if (source) source->Shutdown();
  }

  // First, so that it goes last.
  Runtime runtime;
  ComPtr<IMFMediaSource> source;
  ComPtr<Inbox> inbox;
  ComPtr<IMFSourceReader> reader;
  bool waiting = false;
  UINT32 width = 0;
  UINT32 height = 0;
  LONG stride = 0;
  std::vector<uint8_t> pixels;
};

HRESULT ReaderAttributes(Camera* camera, IMFAttributes** result) {
  ComPtr<IMFAttributes> attributes;
  HRESULT hr = MFCreateAttributes(&attributes, 2);
  if (FAILED(hr)) return hr;
  camera->inbox.Attach(new Inbox());
  hr = attributes->SetUnknown(MF_SOURCE_READER_ASYNC_CALLBACK, camera->inbox.Get());
  if (FAILED(hr)) return hr;
  // Converts whatever the camera sends to RGB.
  hr = attributes->SetUINT32(MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, TRUE);
  if (FAILED(hr)) return hr;
  return attributes.CopyTo(result);
}

// The largest pictures up to 1280x720, or else what the camera is set to.
void ChooseSize(IMFSourceReader* reader) {
  ComPtr<IMFSourceReaderEx> extended;
  if (FAILED(reader->QueryInterface(IID_PPV_ARGS(&extended)))) return;
  ComPtr<IMFMediaType> best;
  UINT64 best_size = 0;
  double best_rate = 0;
  for (DWORD i = 0;; i++) {
    ComPtr<IMFMediaType> type;
    if (FAILED(reader->GetNativeMediaType(kVideo, i, &type))) break;
    UINT32 width = 0, height = 0, frames = 0, seconds = 0;
    if (FAILED(MFGetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, &width, &height)) || width > 1280 || height > 720) {
      continue;
    }
    MFGetAttributeRatio(type.Get(), MF_MT_FRAME_RATE, &frames, &seconds);
    const UINT64 size = UINT64{width} * height;
    const double rate = seconds == 0 ? 0 : static_cast<double>(frames) / seconds;
    if (size > best_size || (size == best_size && rate > best_rate)) {
      best = type;
      best_size = size;
      best_rate = rate;
    }
  }
  DWORD flags = 0;
  if (best) extended->SetNativeMediaType(kVideo, best.Get(), &flags);
}

HRESULT ReadFormat(Camera* camera) {
  ComPtr<IMFMediaType> type;
  HRESULT hr = camera->reader->GetCurrentMediaType(kVideo, &type);
  if (FAILED(hr)) return hr;
  hr = MFGetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, &camera->width, &camera->height);
  if (FAILED(hr)) return hr;
  UINT32 stride = 0;
  if (SUCCEEDED(type->GetUINT32(MF_MT_DEFAULT_STRIDE, &stride))) {
    camera->stride = static_cast<LONG>(stride);
    return S_OK;
  }
  return MFGetStrideForBitmapInfoHeader(MFVideoFormat_RGB32.Data1, camera->width, &camera->stride);
}

HRESULT Start(Camera* camera) {
  IMFSourceReader* reader = camera->reader.Get();
  HRESULT hr = reader->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS), FALSE);
  if (FAILED(hr)) return hr;
  hr = reader->SetStreamSelection(kVideo, TRUE);
  if (FAILED(hr)) return hr;
  ChooseSize(reader);
  ComPtr<IMFMediaType> type;
  hr = MFCreateMediaType(&type);
  if (FAILED(hr)) return hr;
  hr = type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
  if (FAILED(hr)) return hr;
  hr = type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32);
  if (FAILED(hr)) return hr;
  hr = reader->SetCurrentMediaType(kVideo, nullptr, type.Get());
  if (FAILED(hr)) return hr;
  return ReadFormat(camera);
}

HRESULT OpenDevice(Camera* camera, const wchar_t* id) {
  ComPtr<IMFAttributes> device;
  HRESULT hr = MFCreateAttributes(&device, 2);
  if (FAILED(hr)) return hr;
  hr = device->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
  if (FAILED(hr)) return hr;
  hr = device->SetString(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, id);
  if (FAILED(hr)) return hr;
  hr = MFCreateDeviceSource(device.Get(), &camera->source);
  if (FAILED(hr)) return hr;
  ComPtr<IMFAttributes> attributes;
  hr = ReaderAttributes(camera, &attributes);
  if (FAILED(hr)) return hr;
  hr = MFCreateSourceReaderFromMediaSource(camera->source.Get(), attributes.Get(), &camera->reader);
  if (FAILED(hr)) return hr;
  return Start(camera);
}

HRESULT OpenVideo(Camera* camera, const wchar_t* path) {
  ComPtr<IMFAttributes> attributes;
  HRESULT hr = ReaderAttributes(camera, &attributes);
  if (FAILED(hr)) return hr;
  hr = MFCreateSourceReaderFromURL(path, attributes.Get(), &camera->reader);
  if (FAILED(hr)) return hr;
  return Start(camera);
}

template <typename Function>
void* Open(Function open, const wchar_t* argument, int32_t* error) {
  auto camera = std::make_unique<Camera>();
  HRESULT hr = camera->runtime.result();
  if (SUCCEEDED(hr)) hr = open(camera.get(), argument);
  *error = hr;
  return SUCCEEDED(hr) ? camera.release() : nullptr;
}

// Copies the picture to camera->pixels, from blue, green, red to red, green, blue, alpha.
HRESULT Convert(Camera* camera, IMFSample* sample) {
  ComPtr<IMFMediaBuffer> buffer;
  HRESULT hr = sample->ConvertToContiguousBuffer(&buffer);
  if (FAILED(hr)) return hr;
  const size_t width = camera->width;
  const size_t height = camera->height;
  BYTE* data = nullptr;
  DWORD length = 0;
  hr = buffer->Lock(&data, nullptr, &length);
  if (FAILED(hr)) return hr;
  // Rows can be longer than the pixels in them, and with a negative stride the last one comes first.
  const size_t row_length = static_cast<size_t>(camera->stride < 0 ? -camera->stride : camera->stride);
  if (row_length < width * 4 || length < row_length * height) {
    buffer->Unlock();
    return MF_E_BUFFERTOOSMALL;
  }
  camera->pixels.resize(width * height * 4);
  uint8_t* target = camera->pixels.data();
  for (size_t row = 0; row < height; row++) {
    const BYTE* source = data + (camera->stride < 0 ? height - 1 - row : row) * row_length;
    for (size_t column = 0; column < width; column++, source += 4, target += 4) {
      target[0] = source[2];
      target[1] = source[1];
      target[2] = source[0];
      target[3] = 255;
    }
  }
  buffer->Unlock();
  return S_OK;
}

HRESULT ListDevices(std::wstring* result) {
  ComPtr<IMFAttributes> attributes;
  HRESULT hr = MFCreateAttributes(&attributes, 1);
  if (FAILED(hr)) return hr;
  hr = attributes->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
  if (FAILED(hr)) return hr;
  IMFActivate** devices = nullptr;
  UINT32 count = 0;
  hr = MFEnumDeviceSources(attributes.Get(), &devices, &count);
  if (FAILED(hr)) return hr;
  for (UINT32 i = 0; i < count; i++) {
    ComPtr<IMFActivate> device;
    device.Attach(devices[i]);
    wchar_t* id = nullptr;
    wchar_t* name = nullptr;
    UINT32 length = 0;
    if (SUCCEEDED(device->GetAllocatedString(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, &id, &length)) &&
        SUCCEEDED(device->GetAllocatedString(MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, &name, &length))) {
      *result += std::wstring(id) + L"\n" + name + L"\n";
    }
    CoTaskMemFree(id);
    CoTaskMemFree(name);
  }
  CoTaskMemFree(devices);
  return S_OK;
}

}  // namespace

#define EXPORT extern "C" __declspec(dllexport)

// Writes a line with the id and a line with the name of each camera. Returns the number of characters, or an error,
// which is negative.
EXPORT int32_t antasync_camera_list(wchar_t* text, int32_t capacity) {
  Runtime runtime;
  if (FAILED(runtime.result())) return runtime.result();
  std::wstring result;
  const HRESULT hr = ListDevices(&result);
  if (FAILED(hr)) return hr;
  if (result.size() > static_cast<size_t>(capacity)) return E_OUTOFMEMORY;
  std::copy(result.begin(), result.end(), text);
  return static_cast<int32_t>(result.size());
}

EXPORT void* antasync_camera_open(const wchar_t* id, int32_t* error) { return Open(OpenDevice, id, error); }

// For tests on machines without a camera.
EXPORT void* antasync_camera_open_video(const wchar_t* path, int32_t* error) { return Open(OpenVideo, path, error); }

// Returns 1 with a picture, which stays valid until the next call, 0 if none has arrived yet, or an error.
EXPORT int32_t antasync_camera_read(void* handle, const uint8_t** pixels, int32_t* width, int32_t* height) {
  Camera* camera = static_cast<Camera*>(handle);
  if (!camera->waiting) {
    const HRESULT hr = camera->reader->ReadSample(kVideo, 0, nullptr, nullptr, nullptr, nullptr);
    if (FAILED(hr)) return hr;
    camera->waiting = true;
  }
  HRESULT status = S_OK;
  DWORD flags = 0;
  ComPtr<IMFSample> sample;
  if (!camera->inbox->Take(&status, &flags, &sample)) return 0;
  camera->waiting = false;
  if (FAILED(status)) return status;
  if (flags & (MF_SOURCE_READERF_ERROR | MF_SOURCE_READERF_ENDOFSTREAM)) return MF_E_END_OF_STREAM;
  if (flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) {
    const HRESULT hr = ReadFormat(camera);
    if (FAILED(hr)) return hr;
  }
  if (!sample) return 0;
  const HRESULT hr = Convert(camera, sample.Get());
  if (FAILED(hr)) return hr;
  *pixels = camera->pixels.data();
  *width = static_cast<int32_t>(camera->width);
  *height = static_cast<int32_t>(camera->height);
  return 1;
}

EXPORT void antasync_camera_close(void* handle) { delete static_cast<Camera*>(handle); }
