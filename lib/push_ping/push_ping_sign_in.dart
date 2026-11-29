// Push ping gate (portnook fork): not part of upstream Moonfin.
//
// Sign-in for a server whose portnook gate lets only set-up devices through,
// in the app's own look (the same card, toggle, code and fields as the login
// screen). It talks to portnook's sign-in API under `<target>/_pn/` (code:
// `code/start` + `code/check`, password: `login`); the media server checks
// the sign-in, portnook only passes it on. [complete] then sets the device up
// and says what went wrong, if anything, so the page can show it.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:custom_tv_text_field/custom_tv_text_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:moonfin_design/moonfin_design.dart';

import '../l10n/app_localizations.dart';
import '../ui/widgets/login_scaffold.dart';
import '../util/platform_detection.dart';
import 'push_ping.dart' show GateProblem, GateStep;

class PushPingSignInPage extends StatefulWidget {
  const PushPingSignInPage({
    super.key,
    required this.base,
    required this.complete,
    this.device,
  });

  /// `https://host:port` of the server behind the gate.
  final String base;

  /// Sets the device up with a sign-in result (token, user); null when that
  /// worked, else where it failed (shown on the page).
  final Future<GateProblem?> Function(Map<String, dynamic> result) complete;

  /// The app's own device data (client, device, device_id, version): the
  /// media server then issues the token to this app, which signs in with it
  /// right away instead of asking a second time.
  final Map<String, String>? device;

  @override
  State<PushPingSignInPage> createState() => _PushPingSignInPageState();
}

final _kAccent = AppColorScheme.accent;

class _PushPingSignInPageState extends State<PushPingSignInPage> {
  final _http = http.Client();
  final _user = TextEditingController();
  final _pass = TextEditingController();
  final _userKey = GlobalKey<CustomTVTextFieldState>();
  final _passKey = GlobalKey<CustomTVTextFieldState>();
  final _qcFocus = FocusNode();
  final _pwFocus = FocusNode();
  final _userFocus = FocusNode();
  final _passFocus = FocusNode();
  final _signInFocus = FocusNode();
  final _newCodeFocus = FocusNode();
  final _backFocus = FocusNode();

  bool _showCode = true;
  bool _codeOff = false; // Quick Connect switched off on the media server
  String? _code;
  String? _ticket;
  bool _codeEnded = false;
  Timer? _poll;
  int _generation = 0;
  bool _busy = false;
  bool _keyboard = false;
  String? _error;

  bool get _isMoonfin => ThemeRegistry.active.id == ThemeRegistry.moonfinId;
  Color _fg(double a) => (_isMoonfin ? Colors.white : AppColorScheme.onSurface)
      .withValues(alpha: a);
  Color get _fgSolid => _isMoonfin ? Colors.white : AppColorScheme.onSurface;
  Color get _errorColor =>
      _isMoonfin ? const Color(0xFFef4444) : AppColorScheme.statusRequested;
  bool get _de => Localizations.localeOf(context).languageCode == 'de';

  @override
  void initState() {
    super.initState();
    _userFocus.onKeyEvent = (_, e) => _fieldKey(
      e,
      _userFocus,
      up: _codeOff ? null : _pwFocus,
      down: _passFocus,
    );
    _passFocus.onKeyEvent = (_, e) =>
        _fieldKey(e, _passFocus, up: _userFocus, down: _signInFocus);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _qcFocus.requestFocus();
      _startCode();
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _http.close();
    for (final f in [
      _qcFocus,
      _pwFocus,
      _userFocus,
      _passFocus,
      _signInFocus,
      _newCodeFocus,
      _backFocus,
    ]) {
      f.dispose();
    }
    _user.dispose();
    _pass.dispose();
    super.dispose();
  }

  // -- portnook's sign-in API -------------------------------------------------------

  Map<String, String> get _deviceBody => {
    'client': 'Moonfin',
    'device': 'Moonfin ${Platform.operatingSystem}',
    'version': '1',
    ...?widget.device,
  };

  /// The answer, or throws [_Refused] with what to show ([_CodeOff] when the
  /// media server has Quick Connect switched off).
  Future<Map<String, dynamic>> _call(
    String path,
    Map<String, Object?> body,
  ) async {
    final failed = AppLocalizations.of(context).loginFailed;
    final http.Response res;
    try {
      res = await _http
          .post(
            Uri.parse('${widget.base}/_pn/$path'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({..._deviceBody, ...body}),
          )
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      throw _Refused(_t('Server nicht erreichbar.', 'Server not reachable.'));
    }
    if (res.statusCode == 429) {
      throw _Refused(
        _t(
          'Zu viele Versuche. Bitte später nochmals.',
          'Too many attempts. Please try again later.',
        ),
      );
    }
    if (res.statusCode == 409) throw const _CodeOff();
    if (res.statusCode == 401) throw _Refused(failed);
    if (res.statusCode != 200) {
      throw _Refused(
        _t(
          'Anmeldung nicht möglich (${res.statusCode}).',
          'Sign-in not possible (${res.statusCode}).',
        ),
      );
    }
    try {
      final json = jsonDecode(res.body);
      if (json is Map<String, dynamic>) return json;
    } catch (_) {}
    throw _Refused(failed);
  }

  Future<void> _startCode() async {
    final generation = ++_generation;
    _poll?.cancel();
    setState(() {
      _code = null;
      _ticket = null;
      _codeEnded = false;
      _error = null;
    });
    try {
      final r = await _call('code/start', {});
      if (!mounted || generation != _generation) return;
      final code = r['code'], id = r['id'];
      if (code is! String || id is! String) {
        throw _Refused(AppLocalizations.of(context).loginFailed);
      }
      setState(() {
        _code = code;
        _ticket = id;
      });
      var left = 195; // a code lives 10 minutes on the media server
      _poll = Timer.periodic(
        const Duration(seconds: 3),
        (_) => _check(generation, --left),
      );
    } on _CodeOff {
      _switchOffCode();
    } on _Refused catch (e) {
      if (mounted && generation == _generation) _endCode(e.text);
    }
  }

  bool _checking = false;

  Future<void> _check(int generation, int left) async {
    if (left < 0) return _endCode(null);
    if (_checking || _busy || generation != _generation) return;
    _checking = true;
    try {
      final c = await _call('code/check', {'id': _ticket});
      if (!mounted || generation != _generation || c['pending'] == true) return;
      _poll?.cancel();
      await _finish(c);
    } on _CodeOff {
      _switchOffCode();
    } on _Refused catch (e) {
      if (generation == _generation) _endCode(e.text);
    } finally {
      _checking = false;
    }
  }

  void _endCode(String? text) {
    _poll?.cancel();
    if (!mounted) return;
    setState(() {
      _codeEnded = true;
      _error = text;
    });
    _newCodeFocus.requestFocus();
  }

  void _switchOffCode() {
    _poll?.cancel();
    _generation++;
    if (!mounted) return;
    setState(() {
      _codeOff = true;
      _showCode = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _userFocus.requestFocus();
    });
  }

  Future<void> _password() async {
    if (_busy) return;
    if (_user.text.trim().isEmpty) {
      _userFocus.requestFocus();
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _finish(
        await _call('login', {
          'user': _user.text.trim(),
          'password': _pass.text,
        }),
      );
    } on _CodeOff {
      if (mounted) _showError(AppLocalizations.of(context).loginFailed);
    } on _Refused catch (e) {
      _pass.clear();
      _showError(e.text);
    }
  }

  /// A good sign-in: set the device up, then back to adding the server.
  Future<void> _finish(Map<String, dynamic> result) async {
    if (result['token'] is! String) {
      return _showError(AppLocalizations.of(context).loginFailed);
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final problem = await widget.complete(result);
    if (!mounted) return;
    if (problem == null) {
      Navigator.of(context).pop(result);
      return;
    }
    _showError(_problemText(problem));
    if (_showCode) {
      setState(() => _codeEnded = true);
      _newCodeFocus.requestFocus();
    }
  }

  void _showError(String text) {
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = text;
    });
  }

  String _t(String de, String en) => _de ? de : en;

  /// Says which step failed, with the server's answer, so a failed setup can
  /// be told apart on the screen.
  String _problemText(GateProblem p) {
    final code = p.status == 0 ? '' : ' (${p.status})';
    return switch (p.step) {
      GateStep.signIn => AppLocalizations.of(context).loginFailed,
      GateStep.register => _t(
        'Angemeldet, aber dieses Gerät konnte nicht eingerichtet werden.',
        'Signed in, but this device could not be set up.',
      ),
      GateStep.server => _t(
        'Eingerichtet, aber der Server lässt dieses Gerät nicht durch$code.',
        'Set up, but the server does not let this device through$code.',
      ),
      GateStep.entry => _t(
        'Eingerichtet, aber über die eingegebene Adresse geht es nicht weiter$code.',
        'Set up, but the address you entered does not lead through$code.',
      ),
    };
  }

  // -- remote control ----------------------------------------------------------

  KeyEventResult _fieldKey(
    KeyEvent e,
    FocusNode node, {
    FocusNode? up,
    FocusNode? down,
  }) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (PlatformDetection.isTV &&
        !_busy &&
        (e.logicalKey == LogicalKeyboardKey.enter ||
            e.logicalKey == LogicalKeyboardKey.select)) {
      (node == _userFocus ? _userKey : _passKey).currentState?.openKeyboard();
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.arrowUp && up != null) {
      up.requestFocus();
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.arrowDown && down != null) {
      down.requestFocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _select(bool code) {
    if (_showCode == code || _busy) return;
    setState(() {
      _showCode = code;
      _error = null;
    });
    if (code) {
      _startCode();
    } else {
      _poll?.cancel();
      _generation++;
    }
  }

  void _back() {
    _poll?.cancel();
    _generation++;
    Navigator.of(context).pop();
  }

  // -- look (as the login screen) ---------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return SignInBackScope(
      onBack: _back,
      child: LoginScaffold(
        maxWidth: 600,
        header: Padding(
          padding: const EdgeInsets.only(bottom: 24),
          child: Image.asset('assets/images/logo_and_text.png', height: 64),
        ),
        footer: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          height: PlatformDetection.isTV && _keyboard ? 280 : 0,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.signIn,
              style: Theme.of(context).textTheme.headlineSmall
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              l10n.connectingToServer(Uri.parse(widget.base).host),
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: _fg(0.5)),
            ),
            const SizedBox(height: 24),
            if (!_codeOff) ...[
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 12,
                runSpacing: 12,
                children: [
                  _toggle(
                    l10n.quickConnect,
                    _showCode,
                    _qcFocus,
                    () => _select(true),
                  ),
                  _toggle(
                    l10n.password,
                    !_showCode,
                    _pwFocus,
                    () => _select(false),
                  ),
                ],
              ),
              const SizedBox(height: 24),
            ],
            if (_showCode) _codeContent(l10n) else _passwordContent(l10n),
          ],
        ),
      ),
    );
  }

  Widget _codeContent(AppLocalizations l10n) {
    final code = _code;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          l10n.quickConnectInstruction,
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(color: _fg(0.7)),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 20),
        if (code != null && !_codeEnded) ...[
          Text(
            _formatCode(code),
            textAlign: TextAlign.center,
            textDirection: TextDirection.ltr,
            style: TextStyle(
              fontSize: 48,
              fontWeight: FontWeight.bold,
              letterSpacing: 8,
              color: _kAccent,
              fontFamily: 'monospace',
            ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            height: 24,
            width: 24,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: _kAccent.withValues(alpha: 0.7),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            _busy
                ? _t('Gerät wird eingerichtet …', 'Setting up this device …')
                : l10n.waitingForAuthorization,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: _fg(0.5)),
          ),
        ] else if (!_codeEnded && _error == null)
          const CircularProgressIndicator(),
        if (_error != null) ...[
          const SizedBox(height: 16),
          Text(
            _error!,
            textAlign: TextAlign.center,
            style: TextStyle(color: _errorColor),
          ),
        ],
        if (_codeEnded) ...[
          const SizedBox(height: 12),
          _action(l10n.siloCodeSignInNewCode, _newCodeFocus, _startCode),
        ],
        const SizedBox(height: 24),
        _action(l10n.back, _backFocus, _back),
      ],
    );
  }

  Widget _passwordContent(AppLocalizations l10n) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _field(
          _user,
          _userFocus,
          _userKey,
          l10n.username,
          false,
          (_) => _passFocus.requestFocus(),
        ),
        const SizedBox(height: 16),
        _field(
          _pass,
          _passFocus,
          _passKey,
          l10n.password,
          true,
          (_) => _password(),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(_error!, style: TextStyle(color: _errorColor)),
        ],
        const SizedBox(height: 24),
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 12,
          runSpacing: 12,
          children: [
            _action(l10n.back, _backFocus, _back),
            _action(
              l10n.signIn,
              _signInFocus,
              _busy ? null : _password,
              loading: _busy,
            ),
          ],
        ),
      ],
    );
  }

  Widget _toggle(
    String label,
    bool selected,
    FocusNode focus,
    VoidCallback onPressed,
  ) {
    if (selected) {
      return FilledButton(
        focusNode: focus,
        onPressed: onPressed,
        style:
            FilledButton.styleFrom(
              backgroundColor: _kAccent,
              foregroundColor: _fgSolid,
              minimumSize: const Size(120, 44),
              padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 20),
              shape: RoundedRectangleBorder(
                borderRadius: AppRadius.circular(24),
              ),
            ).copyWith(
              side: WidgetStateProperty.resolveWith(
                (s) => s.contains(WidgetState.focused)
                    ? BorderSide(color: _fgSolid, width: 2)
                    : null,
              ),
            ),
        child: Text(label),
      );
    }
    return OutlinedButton(
      focusNode: focus,
      onPressed: onPressed,
      style: _outlined(const EdgeInsets.symmetric(vertical: 12, horizontal: 20))
          .copyWith(minimumSize: const WidgetStatePropertyAll(Size(120, 44))),
      child: Text(label),
    );
  }

  ButtonStyle _outlined(EdgeInsetsGeometry padding) {
    return OutlinedButton.styleFrom(
      foregroundColor: _fg(0.8),
      padding: padding,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.circular(24)),
    ).copyWith(
      side: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.focused)
            ? BorderSide(color: _kAccent, width: 2)
            : BorderSide(color: _fg(0.2)),
      ),
      foregroundColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.focused) ? _kAccent : _fg(0.8),
      ),
    );
  }

  Widget _action(
    String label,
    FocusNode focus,
    VoidCallback? onPressed, {
    bool loading = false,
  }) {
    return OutlinedButton(
      focusNode: focus,
      onPressed: onPressed,
      style: _outlined(
        const EdgeInsets.symmetric(vertical: 14, horizontal: 24),
      ),
      child: loading
          ? SizedBox(
              height: 20,
              width: 20,
              child: CircularProgressIndicator(strokeWidth: 2, color: _fgSolid),
            )
          : Text(label),
    );
  }

  Widget _field(
    TextEditingController controller,
    FocusNode focus,
    GlobalKey<CustomTVTextFieldState> key,
    String label,
    bool secret,
    ValueChanged<String> onSubmitted,
  ) {
    if (PlatformDetection.isTV) {
      return Focus(
        focusNode: focus,
        child: ListenableBuilder(
          listenable: focus,
          builder: (_, _) {
            final focused = focus.hasFocus;
            return CustomTVTextField(
              key: key,
              controller: controller,
              isFocused: focused,
              inputPurpose: secret
                  ? InputPurpose.password
                  : InputPurpose.username,
              hint: label,
              filled: true,
              fillColor: focused ? _fgSolid : _fg(0.08),
              borderRadius: 12,
              borderColor: _fg(0.1),
              focusedBorderColor: _kAccent,
              hintStyle: TextStyle(
                color: focused
                    ? AppColors.black.withValues(alpha: 0.5)
                    : _fg(0.5),
              ),
              textStyle: TextStyle(color: focused ? AppColors.black : _fgSolid),
              textFieldType: secret
                  ? TextFieldType.password
                  : TextFieldType.other,
              popParentOnKeyboardClose: false,
              onFieldSubmitted: onSubmitted,
              onVisibilityChanged: (v) {
                if (_keyboard != v) setState(() => _keyboard = v);
              },
            );
          },
        ),
      );
    }
    return TextField(
      controller: controller,
      focusNode: focus,
      obscureText: secret,
      autocorrect: false,
      enabled: !_busy,
      textInputAction: secret ? TextInputAction.done : TextInputAction.next,
      onSubmitted: onSubmitted,
      style: TextStyle(color: _fgSolid),
      decoration: InputDecoration(
        labelText: label,
        labelStyle: TextStyle(color: _fg(0.5)),
        filled: true,
        fillColor: _fg(0.08),
        enabledBorder: OutlineInputBorder(
          borderRadius: AppRadius.circular(12),
          borderSide: BorderSide(color: _fg(0.1)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: AppRadius.circular(12),
          borderSide: BorderSide(color: _kAccent, width: 2),
        ),
      ),
    );
  }
}

class _Refused implements Exception {
  const _Refused(this.text);
  final String text;
}

class _CodeOff implements Exception {
  const _CodeOff();
}

/// Six digits as 3+3, as the login screen shows a Quick Connect code.
String _formatCode(String code) {
  final digits = code.replaceAll(RegExp(r'[\s-]'), '');
  return digits.length == 6
      ? '${digits.substring(0, 3)} ${digits.substring(3)}'
      : code;
}
