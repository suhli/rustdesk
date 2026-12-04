#ifndef RUNNER_WIN32_TASKBAR_H_
#define RUNNER_WIN32_TASKBAR_H_

#include <flutter/flutter_view_controller.h>

class Win32Taskbar {
 public:
  static void RegisterMethodChannel(flutter::FlutterViewController* controller);
};

#endif  // RUNNER_WIN32_TASKBAR_H_
