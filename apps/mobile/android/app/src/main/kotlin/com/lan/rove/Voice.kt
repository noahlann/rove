package com.lan.rove

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.Locale
import java.util.concurrent.Executors

class Voice(private val host: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "com.lan.rove/voice")
    private val ui = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private var token: String? = null
    private var pending: MethodChannel.Result? = null
    private var finalResult: MethodChannel.Result? = null
    private var engine: SpeechRecognizer? = null
    private var speaker: TextToSpeech? = null
    private var pipe: ParcelFileDescriptor? = null
    private var sink: ParcelFileDescriptor.AutoCloseOutputStream? = null
    @Volatile private var mic: AudioRecord? = null
    private var pcm: ByteArrayOutputStream? = null
    private var text = ""
    private var raw = false
    private var ended = false

    init { channel.setMethodCallHandler(::call) }

    private fun call(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("id") ?: return result.error("voice", "Missing session", null)
        try {
            when (call.method) {
                "capabilities" -> result.success("android")
                "start" -> {
                    cancel()
                    token = id
                    raw = call.argument<Boolean>("raw") == true
                    pending = result
                    if (host.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)
                        host.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 104)
                    else permission(true)
                }
                "finish" -> {
                    if (token != id) return result.error("voice","录音已取消",null)
                    finalResult = result
                    stopAudio()
                    if (ended || engine == null) complete(id)
                    else {
                        engine?.stopListening()
                        ui.postDelayed({ complete(id) }, 2200)
                    }
                }
                "cancel" -> { if (token == id) cancel(); result.success(null) }
                "speak" -> {
                    cancel()
                    token = id
                    speak(id,call.argument<String>("text").orEmpty())
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            if (result === pending) pending = null
            if (result === finalResult) finalResult = null
            cancel()
            result.error("voice",e.message,null)
        }
    }

    fun permission(granted: Boolean) {
        val id = token ?: return
        val reply = pending ?: return
        pending = null
        try {
            check(granted) { "请允许麦克风权限" }
            val offline = Build.VERSION.SDK_INT >= 31 && SpeechRecognizer.isOnDeviceRecognitionAvailable(host)
            val share = Build.VERSION.SDK_INT >= 33 && offline
            if (raw || share) startAudio(id, share && !raw)
            if (!raw) {
                check(offline || SpeechRecognizer.isRecognitionAvailable(host)) { "没有系统语音识别服务" }
                val recognizer = if (Build.VERSION.SDK_INT >= 31 && offline)
                    SpeechRecognizer.createOnDeviceSpeechRecognizer(host) else SpeechRecognizer.createSpeechRecognizer(host)
                engine = recognizer
                recognizer.setRecognitionListener(listener(id))
                recognizer.startListening(Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE,"zh-CN")
                    putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS,true)
                    putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE,true)
                    if (Build.VERSION.SDK_INT >= 33 && share) {
                        putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE,pipe)
                        putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_SAMPLING_RATE,16000)
                        putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_CHANNEL_COUNT,1)
                        putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_ENCODING,AudioFormat.ENCODING_PCM_16BIT)
                    }
                })
            }
            ui.postDelayed({ if (id == token) { stopAudio(); event(id,"end") } },60000)
            reply.success(null)
        } catch (e: Exception) {
            cancel()
            reply.error("voice",e.message,null)
        }
    }

    private fun event(id:String, type:String, value:String = "") {
        if (token == id) channel.invokeMethod(type,mapOf("id" to id, "text" to value))
    }

    private fun listener(id:String) = object: RecognitionListener {
        override fun onResults(data:Bundle?) {
            update(data)
            done()
        }
        override fun onPartialResults(data:Bundle?) { update(data) }
        private fun update(data:Bundle?) {
            if (token != id) return
            text = data?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()?.take(8192) ?: return
            event(id,"partial",text)
        }
        private fun done(){
            if (id != token) return
            ended = true
            if (finalResult != null) complete(id) else event(id,"end")
        }
        override fun onError(code:Int) {
            if (id != token) return
            event(id,"warning","系统语音识别失败：$code")
            if (mic == null) done() else ended=true
        }
        override fun onReadyForSpeech(params:Bundle?) {}
        override fun onBeginningOfSpeech() {}
        override fun onEndOfSpeech() {}
        override fun onRmsChanged(rmsdB:Float) {}
        override fun onBufferReceived(buffer:ByteArray?) {}
        override fun onEvent(eventType:Int, params:Bundle?) {}
    }

    private fun startAudio(id:String, share:Boolean){
        val channel = AudioFormat.CHANNEL_IN_MONO
        val format = AudioFormat.ENCODING_PCM_16BIT
        val length = AudioRecord.getMinBufferSize(16000,channel,format)
        check(length>0) { "麦克风不支持 16 kHz" }
        val recorder = AudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION,16000,channel,format,maxOf(4096,length))
        mic = recorder
        val buffer = ByteArrayOutputStream(1920000)
        pcm = buffer
        if (share) {
            val ends=ParcelFileDescriptor.createPipe()
            pipe=ends[0]
            sink=ParcelFileDescriptor.AutoCloseOutputStream(ends[1])
        }
        val out=sink
        recorder.startRecording()
        worker.execute {
            val block=ByteArray(1280)
            var forward=share
            while (mic === recorder && buffer.size()<1920000) {
                val n=recorder.read(block,0,minOf(block.size,1920000-buffer.size()))
                if (n<=0 || mic !== recorder) break
                buffer.write(block,0,n)
                if (forward) try { out?.write(block,0,n) } catch (_:Exception){forward=false}
            }
            ui.post { if (mic === recorder) { stopAudio(); event(id,"end") } }
        }
    }

    private fun stopAudio(){
        val recorder=mic
        mic=null
        runCatching { pipe?.close() }
        runCatching { sink?.close() }
        pipe=null
        sink=null
        runCatching { recorder?.stop() }
        recorder?.release()
    }

    private fun complete(id:String) {
        if (id != token) return
        val result=finalResult ?: return
        finalResult=null
        val data=mapOf("text" to text, "pcm" to pcm?.toByteArray())
        cancel()
        result.success(data)
    }

    private fun speak(id:String, words:String) {
        speaker=TextToSpeech(host) { status -> ui.post {
            if (id!=token) return@post
            val tts=speaker ?: return@post
            if(status!=TextToSpeech.SUCCESS || tts.setLanguage(Locale.SIMPLIFIED_CHINESE)<0) {
                event(id,"spoken","中文朗读不可用")
                return@post
            }
            tts.setOnUtteranceProgressListener(object: UtteranceProgressListener(){
                override fun onStart(key:String) {}
                override fun onDone(key:String) { ui.post {event(id,"spoken")} }
                @Deprecated("Android compatibility")
                override fun onError(key:String) { ui.post {event(id,"spoken","朗读失败")} }
            })
            if(tts.speak(words,TextToSpeech.QUEUE_FLUSH,null,id)==TextToSpeech.ERROR)event(id,"spoken","朗读失败")
        } }
    }

    fun cancel(){
        token=null
        ui.removeCallbacksAndMessages(null)
        stopAudio()
        engine?.destroy()
        engine=null
        speaker?.shutdown()
        speaker=null
        pending?.error("cancelled","录音已取消",null)
        finalResult?.error("cancelled","录音已取消",null)
        pending=null
        finalResult=null
        pcm=null
        text=""
        ended=false
    }
    fun close(){
        cancel()
        worker.shutdownNow()
        channel.setMethodCallHandler(null)
    }
}
