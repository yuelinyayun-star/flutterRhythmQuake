import '../../models/quake_message.dart';

abstract interface class SourceAdmission {
  bool accept(QuakeMessage event);
  void close();
}

