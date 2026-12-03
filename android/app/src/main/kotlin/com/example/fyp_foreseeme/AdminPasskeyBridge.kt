package com.example.fyp_foreseeme

import android.app.Activity
import android.content.pm.ApplicationInfo
import android.os.Build
import android.util.Log
import androidx.credentials.CreatePublicKeyCredentialRequest
import androidx.credentials.CreatePublicKeyCredentialResponse
import androidx.credentials.CredentialManager
import androidx.credentials.GetCredentialRequest
import androidx.credentials.GetPublicKeyCredentialOption
import androidx.credentials.PublicKeyCredential
import androidx.credentials.exceptions.CreateCredentialCancellationException
import androidx.credentials.exceptions.CreateCredentialException
import androidx.credentials.exceptions.CreateCredentialNoCreateOptionException
import androidx.credentials.exceptions.CreateCredentialProviderConfigurationException
import androidx.credentials.exceptions.GetCredentialCancellationException
import androidx.credentials.exceptions.GetCredentialException
import androidx.credentials.exceptions.NoCredentialException
import androidx.credentials.exceptions.publickeycredential.CreatePublicKeyCredentialDomException
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

internal class AdminPasskeyBridge(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "fyp_foreseeme/admin_passkeys")
    private val scope = CoroutineScope(Dispatchers.Main + SupervisorJob())
    private var busy = false

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "create" && call.method != "get") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
                result.error("unsupported", null, null)
                return@setMethodCallHandler
            }
            val options = call.arguments as? String
            if (options.isNullOrEmpty() || busy) {
                result.error("invalid_request", null, null)
                return@setMethodCallHandler
            }
            busy = true
            scope.launch {
                try {
                    val manager = CredentialManager.create(activity)
                    val json = if (call.method == "create") {
                        val response = manager.createCredential(activity, CreatePublicKeyCredentialRequest(options))
                        (response as? CreatePublicKeyCredentialResponse)?.registrationResponseJson
                    } else {
                        val request = GetCredentialRequest(listOf(GetPublicKeyCredentialOption(options)))
                        val response = manager.getCredential(activity, request)
                        (response.credential as? PublicKeyCredential)?.authenticationResponseJson
                    }
                    if (json == null) result.error("no_credential", null, null) else result.success(json)
                } catch (_: CancellationException) {
                    result.error("cancelled", null, null)
                } catch (_: GetCredentialCancellationException) {
                    result.error("cancelled", null, null)
                } catch (_: NoCredentialException) {
                    result.error("no_credential", null, null)
                } catch (error: CreateCredentialException) {
                    val domError = (error as? CreatePublicKeyCredentialDomException)
                        ?.domError?.javaClass?.simpleName
                    val code = when {
                        error is CreateCredentialCancellationException -> "cancelled"
                        error is CreateCredentialNoCreateOptionException ||
                            error is CreateCredentialProviderConfigurationException -> "provider_unavailable"
                        domError == "DataError" &&
                            error.message?.contains("RP ID cannot be validated", ignoreCase = true) == true ->
                            "rp_validation_failed"
                        else -> "create_failed"
                    }
                    val reference = if (activity.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0) {
                        // Report only library exception types. Provider messages can contain private data.
                        val type = error.javaClass.simpleName
                        val category = listOfNotNull(type, domError).joinToString("/")
                        Log.w("ForeSeeMePasskeys", "create failed: $category")
                        category
                    } else {
                        null
                    }
                    result.error(code, null, reference)
                } catch (_: GetCredentialException) {
                    result.error("credential_error", null, null)
                } catch (_: IllegalArgumentException) {
                    result.error("invalid_request", null, null)
                } finally {
                    busy = false
                }
            }
        }
    }

    fun close() {
        scope.cancel()
        channel.setMethodCallHandler(null)
    }
}
