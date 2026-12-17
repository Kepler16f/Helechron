import 'package:celechron/utils/platform_features.dart';
import 'package:flutter/cupertino.dart';
import 'package:get/get.dart';
import 'package:celechron/design/components/ael_components.dart';
import 'package:celechron/design/icons/ael_icons.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/model/scholar.dart';

import '../../worker/ecard_widget_messenger.dart';
import 'option_controller.dart';
import 'package:celechron/design/theme/ael_theme.dart';

class LoginForm extends StatefulWidget {
  final VoidCallback? onLoginSuccess;

  const LoginForm({super.key, this.onLoginSuccess});

  @override
  State<LoginForm> createState() => _LoginFormState();
}

class _LoginFormState extends State<LoginForm> {
  late final TextEditingController usernameController;
  final TextEditingController passwordController = TextEditingController();
  final buttonPressed = false.obs;

  @override
  void initState() {
    super.initState();
    String initialUsername = '';
    if (Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) {
      initialUsername =
          Get.find<Rx<Scholar>>(tag: 'scholar').value.username?.trim() ?? '';
    }
    usernameController = TextEditingController(text: initialUsername);
  }

  @override
  void dispose() {
    usernameController.dispose();
    passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = AelTheme.colorsOf(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 50,
          child: CupertinoTextField(
            controller: usernameController,
            keyboardType: TextInputType.number,
            style: TextStyle(color: colors.textPrimary, fontSize: 15.5),
            placeholderStyle: TextStyle(color: colors.textTertiary),
            placeholder: '请输入学号',
            prefix: Padding(
              padding: const EdgeInsets.only(left: AelSpacing.lg),
              child: Text(
                '学号',
                style: TextStyle(
                  color: colors.textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            padding: const EdgeInsets.symmetric(horizontal: AelSpacing.md),
            decoration: BoxDecoration(
              color: colors.tonalTileBg,
              borderRadius: BorderRadius.circular(AelRadius.tile),
            ),
          ),
        ),
        const SizedBox(height: AelSpacing.md),
        SizedBox(
          height: 50,
          child: CupertinoTextField(
            controller: passwordController,
            obscureText: true,
            style: TextStyle(color: colors.textPrimary, fontSize: 15.5),
            placeholderStyle: TextStyle(color: colors.textTertiary),
            placeholder: '请输入统一身份认证密码',
            prefix: Padding(
              padding: const EdgeInsets.only(left: AelSpacing.lg),
              child: Text(
                '密码',
                style: TextStyle(
                  color: colors.textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            padding: const EdgeInsets.symmetric(horizontal: AelSpacing.md),
            decoration: BoxDecoration(
              color: colors.tonalTileBg,
              borderRadius: BorderRadius.circular(AelRadius.tile),
            ),
          ),
        ),
        const SizedBox(height: AelSpacing.lg),
        Obx(
          () => AelButton(
            expanded: true,
            icon: buttonPressed.value ? null : AelIcons.check,
            label: buttonPressed.value ? '正在登录...' : '登录',
            onPressed: buttonPressed.value
                ? null
                : () async {
                    final inputUser = usernameController.value.text.trim();
                    final inputPass = passwordController.value.text;
                    if (inputUser.isEmpty || inputPass.isEmpty) {
                      showAelAlertDialog(
                        context: context,
                        title: '请输入完整凭据',
                        message: '学号与统一身份认证密码均不能为空。',
                      );
                      return;
                    }
                    buttonPressed.value = true;
                    final scholar = Get.find<Rx<Scholar>>(tag: 'scholar');
                    final val = scholar.value;
                    final prevUser = val.username;
                    final prevPass = val.password;
                    val.username = inputUser;
                    val.password = inputPass;
                    final value = await val.login();
                    if (value.every((e) => e == null)) {
                      await val.refresh(onPartialUpdate: scholar.refresh);
                      scholar.refresh();
                      buttonPressed.value = false;
                      if (Get.isRegistered<OptionController>(
                        tag: 'optionController',
                      )) {
                        Get.find<OptionController>(
                              tag: 'optionController',
                            ).pushOnGradeChange =
                            PlatformFeatures.hasBackgroundRefresh;
                      }
                      widget.onLoginSuccess?.call();
                      if (context.mounted) {
                        Navigator.of(context).pop();
                      }
                    } else {
                      val.username = prevUser;
                      val.password = prevPass;
                      scholar.refresh();
                      buttonPressed.value = false;
                      if (!context.mounted) return;
                      showAelAlertDialog(
                        context: context,
                        title: '登录失败',
                        message: value
                            .where((e) => e != null)
                            .fold('', (p, v) => '$p\n$v')
                            .trim(),
                      );
                    }
                    ECardWidgetMessenger.update();
                  },
          ),
        ),
      ],
    );
  }
}
