#ifndef RUNNER_DESK_H_
#define RUNNER_DESK_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// The Linux side of lib/platform.dart, lib/notify.dart and lib/desk.dart:
// notifications, and what closing the window means. Both arguments have to live
// as long as the program.
void desk_start(GtkWindow* window, FlView* view);

#endif  // RUNNER_DESK_H_
