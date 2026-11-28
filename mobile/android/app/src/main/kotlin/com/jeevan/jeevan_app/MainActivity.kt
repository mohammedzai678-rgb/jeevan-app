package com.jeevan.jeevan_app

import android.telephony.SmsManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.TimeZone

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // ── Device utilities channel ──────────────────────────────────────────
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jeevan/device")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getTimeZoneId" -> result.success(TimeZone.getDefault().id)
                    "speakPrompt" -> {
                        val prompt = call.argument<String>("text")?.trim().orEmpty()
                        if (prompt.isEmpty()) {
                            result.error("empty_prompt", "Speech text is empty", null)
                        } else {
                            val urgent = call.argument<Boolean>("urgent") == true
                            VoicePromptPlayer.speak(
                                applicationContext,
                                prompt,
                                urgent = urgent,
                                channel = call.argument<String>("channel")
                                    ?.trim()
                                    ?.takeIf { it.isNotEmpty() },
                                onFailure = {
                                    VoicePromptPlayer.fallbackTone(applicationContext)
                                },
                            )
                            result.success(null)
                        }
                    }
                    "syncMedicationVoiceAlarms" -> {
                        val schedules = (call.arguments as? List<*>)
                            ?.mapNotNull { item ->
                                val row = item as? Map<*, *> ?: return@mapNotNull null
                                val id = (row["id"] as? Number)?.toInt() ?: return@mapNotNull null
                                val name = row["name"] as? String ?: return@mapNotNull null
                                val time = row["time"] as? String ?: return@mapNotNull null
                                MedicationVoiceSchedule(id, name, time)
                            }.orEmpty()
                        MedicineVoiceAlarmScheduler.sync(applicationContext, schedules)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        // ── SMS channel — sends directly via device SIM (SosController) ───────
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jeevan/sms")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "sendSms" -> {
                        val to   = call.argument<String>("to")   ?: ""
                        val body = call.argument<String>("body") ?: ""
                        if (to.isEmpty() || body.isEmpty()) {
                            result.error("invalid_args", "to and body are required", null)
                            return@setMethodCallHandler
                        }
                        try {
                            @Suppress("DEPRECATION")
                            val smsManager: SmsManager =
                                if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.S) {
                                    applicationContext.getSystemService(SmsManager::class.java)
                                } else {
                                    SmsManager.getDefault()
                                }

                            val parts = smsManager.divideMessage(body)
                            if (parts.size > 1) {
                                smsManager.sendMultipartTextMessage(to, null, parts, null, null)
                            } else {
                                smsManager.sendTextMessage(to, null, body, null, null)
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("sms_error", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

}
// Jeevan sync: 2026-11-13
