#include "control.h"
#include "omnivoice.h"
#include <memory>
#include <vector>
#include <mutex>
#include <string>
// One model/context stays mapped for the process lifetime. Releasing it calls
// omnivoice.cpp's teardown, which can close a descriptor Android has already
// reclaimed and abort under fdsan; keeping it also avoids reloading 1.4 GB for
// every take. Only one OmniVoice pair is installed at a time.
static std::mutex context_mutex;
static std::string context_key;
static ov_context* context_cache=nullptr;
static ov_context* acquire_context(const char* model,const char* codec) {
    std::lock_guard<std::mutex> lock(context_mutex);
    const std::string key=std::string(model?model:"")+"\n"+(codec?codec:"");
    if(context_cache&&key==context_key) return context_cache;
    ov_init_params init{}; ov_init_default_params(&init); init.model_path=model;init.codec_path=codec;init.use_fa=false;
    ov_context* context=ov_init(&init);
    if(context) {context_cache=context;context_key=key;}
    return context;
}
extern "C" JNIEXPORT jint JNICALL Java_com_voicestudio_mobile_local_NativeBridge_omniAbi(JNIEnv*,jobject) {return OV_ABI_VERSION;}
extern "C" JNIEXPORT jfloatArray JNICALL Java_com_voicestudio_mobile_local_NativeBridge_cloneAudio(JNIEnv* e,jobject,jstring model,jstring codec,jstring text,jstring refText,jfloatArray reference,jstring language,jobject control) {
    Utf8 m(e,model),c(e,codec),t(e,text),r(e,refText),l(e,language); Control ctl(e,control);
    ensure_std_fds();
    ov_log_set([](ov_log_level,const char*,void*){},nullptr);
    if(Control::cancelled(&ctl))return nullptr;
    ov_context* context=acquire_context(m.chars,c.chars);
    if(!context){fail(e);return nullptr;} ctl.progress(0.2f);
    std::vector<float> ref(e->GetArrayLength(reference));e->GetFloatArrayRegion(reference,0,ref.size(),ref.data());
    ov_tts_params params{};ov_tts_default_params(&params);params.text=t.chars;params.ref_text=r.chars;
    // Short texts (a clone preview, a short line) do not need the full 32-step
    // schedule; halving it keeps slow phones from sitting on one bar for minutes.
    params.mg_num_step=t.storage.size()<=120?16:32;
    // Empty or "auto" lets omnivoice.cpp detect the language from the text.
    params.lang=(!l.storage.empty()&&l.storage!="auto"&&l.storage!="Auto")?l.chars:nullptr;
    params.ref_audio_24k=ref.data();params.ref_n_samples=ref.size();
    ov_audio audio{};auto status=ov_synthesize(context,&params,&audio);
    jfloatArray result=nullptr;
    const bool cancelled=Control::cancelled(&ctl);
    if(status==OV_STATUS_OK&&!cancelled){result=e->NewFloatArray(audio.n_samples);e->SetFloatArrayRegion(result,0,audio.n_samples,audio.samples);ctl.progress(1.f);}
    else if(status!=OV_STATUS_CANCELLED&&!cancelled)fail(e);
    ov_audio_free(&audio);
    if(ctl.failed)fail(e);return result;
}

extern "C" JNIEXPORT jfloatArray JNICALL Java_com_voicestudio_mobile_local_NativeBridge_designAudio(JNIEnv* e,jobject,jstring model,jstring codec,jstring text,jstring instruction,jlong seed,jstring language,jobject control) {
    Utf8 m(e,model),c(e,codec),t(e,text),i(e,instruction),l(e,language); Control ctl(e,control);
    ensure_std_fds();
    ov_log_set([](ov_log_level,const char*,void*){},nullptr);
    if(Control::cancelled(&ctl)) return nullptr;
    ov_context* context=acquire_context(m.chars,c.chars);
    if(!context){fail(e);return nullptr;} ctl.progress(.2f);
    ov_tts_params params{};ov_tts_default_params(&params);params.text=t.chars;params.instruct=i.chars;params.mg_seed=static_cast<uint64_t>(seed);
    params.mg_num_step=t.storage.size()<=120?16:32;
    params.lang=(!l.storage.empty()&&l.storage!="auto"&&l.storage!="Auto")?l.chars:nullptr;
    ov_audio audio{};auto status=ov_synthesize(context,&params,&audio);
    jfloatArray result=nullptr;
    const bool cancelled=Control::cancelled(&ctl);
    if(status==OV_STATUS_OK&&!cancelled){result=e->NewFloatArray(audio.n_samples);e->SetFloatArrayRegion(result,0,audio.n_samples,audio.samples);ctl.progress(1.f);}
    else if(status!=OV_STATUS_CANCELLED&&!cancelled)fail(e);
    ov_audio_free(&audio);
    if(ctl.failed)fail(e);return result;
}
