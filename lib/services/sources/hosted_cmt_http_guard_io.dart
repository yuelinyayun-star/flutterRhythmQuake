import 'dart:io';

// Isolates do not inherit a parent's custom HttpOverrides (proxy, cert, etc).
// Preserve that transport explicitly rather than silently bypassing it.
bool get canIsolateCmtHttp => HttpOverrides.current == null;
