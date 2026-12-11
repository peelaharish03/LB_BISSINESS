import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pinput/pinput.dart';
import 'package:smart_auth/smart_auth.dart';

/// How the field reads the OTP SMS on Android. iOS always uses the keyboard
/// suggestion bar via [AutofillHints.oneTimeCode]; no native code is needed.
enum OtpAndroidAutofill {
  /// SMS Retriever API: fully automatic, no dialog. Requires the SMS to end
  /// with the 11-character app hash (see [OtpInputField.logAppSignature]).
  smsRetriever,

  /// SMS User Consent API: the user taps "Allow" once. Works with any SMS
  /// template, no app hash required.
  userConsent,

  /// Do not listen for SMS on Android (manual entry / paste only).
  none,
}

/// Reusable OTP input: pinput boxes, Android SMS autofill (via smart_auth),
/// iOS one-time-code autofill, auto-submit on completion, and a resend button
/// with a countdown that restarts the SMS listener.
///
/// Neither Android API needs READ_SMS / RECEIVE_SMS permissions.
class OtpInputField extends StatefulWidget {
  const OtpInputField({
    super.key,
    required this.onCompleted,
    this.onResend,
    this.controller,
    this.length = 6,
    this.androidAutofill = OtpAndroidAutofill.userConsent,
    this.senderPhoneNumber,
    this.resendCooldown = const Duration(seconds: 30),
    this.errorText,
    this.onChanged,
    this.enabled = true,
    this.autofocus = true,
    this.accentColor = const Color(0xFFF97316),
  });

  /// Called once all digits are filled (typed, pasted or autofilled).
  final ValueChanged<String> onCompleted;

  /// Requests a new OTP. Return `true` when the SMS was sent; the countdown
  /// and the SMS listener then restart. `null` hides the resend row.
  final Future<bool> Function()? onResend;

  final TextEditingController? controller;
  final int length;
  final OtpAndroidAutofill androidAutofill;

  /// Optional sender number for the User Consent API filter.
  final String? senderPhoneNumber;

  final Duration resendCooldown;
  final String? errorText;
  final ValueChanged<String>? onChanged;
  final bool enabled;
  final bool autofocus;
  final Color accentColor;

  /// Prints the SMS Retriever app hash for the build currently running.
  /// Debug, release and Play-signed builds each have a different hash.
  static Future<String?> logAppSignature() async {
    if (defaultTargetPlatform != TargetPlatform.android) return null;
    final res = await SmartAuth.instance.getAppSignature();
    debugPrint('[OTP] SMS Retriever app hash: ${res.data}');
    return res.data;
  }

  @override
  State<OtpInputField> createState() => _OtpInputFieldState();
}

class _OtpInputFieldState extends State<OtpInputField> {
  // The Retriever / Consent listeners expire after 5 minutes on their own.
  static const _listenerTimeout = Duration(minutes: 5);

  final _smartAuth = SmartAuth.instance;
  final _focusNode = FocusNode();
  TextEditingController? _ownController;

  Timer? _countdown;
  int _secondsLeft = 0;
  bool _resending = false;

  // Incremented on every (re)start so results from a stale listener are
  // ignored after resend or dispose.
  int _listenSession = 0;
  bool _autoRestarted = false;

  TextEditingController get _controller =>
      widget.controller ?? (_ownController ??= TextEditingController());

  bool get _listensForSms =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.android &&
      widget.androidAutofill != OtpAndroidAutofill.none;

  @override
  void initState() {
    super.initState();
    _startCountdown();
    _startSmsListener();
    if (kDebugMode &&
        widget.androidAutofill == OtpAndroidAutofill.smsRetriever) {
      OtpInputField.logAppSignature();
    }
  }

  @override
  void dispose() {
    _countdown?.cancel();
    _stopSmsListener();
    _focusNode.dispose();
    _ownController?.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // SMS listener
  // ---------------------------------------------------------------------------

  Future<void> _startSmsListener({bool isAutoRestart = false}) async {
    if (!_listensForSms) return;
    if (!isAutoRestart) _autoRestarted = false;

    await _stopSmsListener();
    final session = ++_listenSession;
    final startedAt = DateTime.now();
    final matcher = '(?<!\\d)\\d{${widget.length}}(?!\\d)';

    final res = widget.androidAutofill == OtpAndroidAutofill.smsRetriever
        ? await _smartAuth.getSmsWithRetrieverApi(matcher: matcher)
        : await _smartAuth.getSmsWithUserConsentApi(
            matcher: matcher,
            senderPhoneNumber: widget.senderPhoneNumber,
          );

    if (!mounted || session != _listenSession) return;

    final code = res.data?.code;
    if (code != null && code.length == widget.length) {
      _controller.setText(code);
      return;
    }

    // The 5-minute timeout surfaces as a failure. Re-arm once so a late SMS
    // is still caught; manual entry keeps working regardless.
    final timedOut =
        DateTime.now().difference(startedAt) >= _listenerTimeout * 0.9;
    if (res.hasError && timedOut && !_autoRestarted) {
      _autoRestarted = true;
      _startSmsListener(isAutoRestart: true);
    }
  }

  Future<void> _stopSmsListener() async {
    if (!_listensForSms) return;
    _listenSession++;
    if (widget.androidAutofill == OtpAndroidAutofill.smsRetriever) {
      await _smartAuth.removeSmsRetrieverApiListener();
    } else {
      await _smartAuth.removeUserConsentApiListener();
    }
  }

  // ---------------------------------------------------------------------------
  // Resend countdown
  // ---------------------------------------------------------------------------

  void _startCountdown() {
    _countdown?.cancel();
    _secondsLeft = widget.resendCooldown.inSeconds;
    _countdown = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return timer.cancel();
      setState(() => _secondsLeft--);
      if (_secondsLeft <= 0) timer.cancel();
    });
  }

  Future<void> _handleResend() async {
    if (_secondsLeft > 0 || _resending || widget.onResend == null) return;
    setState(() => _resending = true);
    final sent = await widget.onResend!();
    if (!mounted) return;
    setState(() => _resending = false);
    if (!sent) return;

    _controller.clear();
    _focusNode.requestFocus();
    _startCountdown();
    _startSmsListener();
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final defaultTheme = PinTheme(
      width: 48,
      height: 56,
      textStyle: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFF9CA3AF)),
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Pinput(
          length: widget.length,
          controller: _controller,
          focusNode: _focusNode,
          enabled: widget.enabled,
          autofocus: widget.autofocus,
          // iOS: shows the code from Messages in the keyboard suggestion bar.
          autofillHints: const [AutofillHints.oneTimeCode],
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          defaultPinTheme: defaultTheme,
          focusedPinTheme: defaultTheme.copyBorderWith(
            border: Border.all(color: widget.accentColor, width: 2),
          ),
          errorPinTheme: defaultTheme.copyBorderWith(
            border: Border.all(color: Colors.red),
          ),
          forceErrorState: widget.errorText != null,
          errorText: widget.errorText,
          errorTextStyle: const TextStyle(color: Colors.red, fontSize: 12),
          onChanged: widget.onChanged,
          onCompleted: widget.onCompleted,
        ),
        if (widget.onResend != null) ...[
          const SizedBox(height: 16),
          _buildResendRow(),
        ],
      ],
    );
  }

  Widget _buildResendRow() {
    if (_resending) {
      return SizedBox(
        height: 20,
        width: 20,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: widget.accentColor,
        ),
      );
    }
    if (_secondsLeft > 0) {
      return Text(
        'Resend OTP in ${_secondsLeft}s',
        style: const TextStyle(color: Color(0xFF6B7280)),
      );
    }
    return TextButton(
      onPressed: widget.enabled ? _handleResend : null,
      child: Text(
        'Resend OTP',
        style: TextStyle(
          color: widget.accentColor,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
