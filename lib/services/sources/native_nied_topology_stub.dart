class NativeNiedTopology {
  static bool get supported => false;
  static bool get requiresArrayDirectory => false;
  static bool get frameOutputSupported => false;
  static (int, int, List<(int, int, int, int, int)>) frameOutput(
    List<int> rows,
    bool chooseReceipt,
  ) => throw UnsupportedError('Native NIED frame output');
  static bool get arrayDirectorySupported => false;
  static int arrayDirectory(Map<String, Object?> request) =>
      throw UnsupportedError('Native NIED array directory');
  static List<dynamic> build(
    List<int> ids,
    List<double> coordinates,
    List<String> codes,
  ) => throw UnsupportedError('Native NIED topology requires Windows');
}
