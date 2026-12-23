import 'package:aves_model/aves_model.dart';

mixin AiTaggingSettings on SettingsAccess {
  /// base address of the tagger service, e.g. `http://192.168.1.10:8899`
  String get aiTaggingServer => getString(SettingKeys.aiTaggingServerKey) ?? '';

  set aiTaggingServer(String newValue) =>
      set(SettingKeys.aiTaggingServerKey, newValue);

  /// optional shared token, if the service was started with one
  String get aiTaggingToken => getString(SettingKeys.aiTaggingTokenKey) ?? '';

  set aiTaggingToken(String newValue) =>
      set(SettingKeys.aiTaggingTokenKey, newValue);

  /// how many images to send in one request
  int get aiTaggingBatchSize => getInt(SettingKeys.aiTaggingBatchSizeKey) ?? 8;

  set aiTaggingBatchSize(int newValue) =>
      set(SettingKeys.aiTaggingBatchSizeKey, newValue);

  /// how many thumbnails to decode at once
  ///
  /// Sending several entries in one native call lets thumbnail decoding for
  /// the next image overlap the current ONNX inference and removes a channel
  /// round trip per image. 16 entries are still only a few MB of thumbnails.
  int get aiTaggingConcurrency =>
      getInt(SettingKeys.aiTaggingConcurrencyKey) ?? 8;

  set aiTaggingConcurrency(int newValue) =>
      set(SettingKeys.aiTaggingConcurrencyKey, newValue);

  /// Maximum number of character tags published for one image.
  ///
  /// Crowded illustrations often contain more than the former fixed limit of
  /// three characters. Keep the value in a deliberate range so an accidental
  /// huge value does not turn every busy illustration into a tag cloud.
  int get aiTaggingMaxCharacters =>
      (getInt(SettingKeys.aiTaggingMaxCharactersKey) ?? 3).clamp(1, 20);

  set aiTaggingMaxCharacters(int newValue) {
    set(SettingKeys.aiTaggingMaxCharactersKey, newValue.clamp(1, 20));
  }

  /// tags scoring below this are dropped, so a wrong guess does not pollute the library
  double get aiTaggingMinScore =>
      getDouble(SettingKeys.aiTaggingMinScoreKey) ?? 0.35;

  set aiTaggingMinScore(double newValue) =>
      set(SettingKeys.aiTaggingMinScoreKey, newValue);

  /// keep general tags (wardrobe, scenery, style...) and not only the characters
  bool get aiTaggingIncludeGeneral =>
      getBool(SettingKeys.aiTaggingIncludeGeneralKey) ?? false;

  set aiTaggingIncludeGeneral(bool newValue) =>
      set(SettingKeys.aiTaggingIncludeGeneralKey, newValue);

  /// Show character names in Chinese while keeping canonical English values
  /// in the tag store.
  bool get aiTaggingUseChinese =>
      getBool(SettingKeys.aiTaggingUseChineseKey) ?? true;

  set aiTaggingUseChinese(bool newValue) =>
      set(SettingKeys.aiTaggingUseChineseKey, newValue);

  /// Run WD14 on the phone instead of uploading thumbnails to the desktop.
  bool get aiTaggingUseOnDevice =>
      getBool(SettingKeys.aiTaggingUseOnDeviceKey) ?? true;

  set aiTaggingUseOnDevice(bool newValue) =>
      set(SettingKeys.aiTaggingUseOnDeviceKey, newValue);

  /// Experimental test build: learn extra character labels from examples
  /// already in the library and suppress labels the user marked as wrong.
  bool get aiTaggingLearningEnabled =>
      getBool(SettingKeys.aiTaggingLearningEnabledKey) ?? true;

  set aiTaggingLearningEnabled(bool newValue) =>
      set(SettingKeys.aiTaggingLearningEnabledKey, newValue);

  /// Character tags the user permanently blocked. They are removed from the
  /// library, skipped by suggestions and never published by tagging again.
  List<String> get aiTaggingDisabledTags =>
      getStringList(SettingKeys.aiTaggingDisabledTagsKey) ?? const [];

  set aiTaggingDisabledTags(List<String> newValue) =>
      set(SettingKeys.aiTaggingDisabledTagsKey, newValue);

  /// Selected source groups (e.g. `东方Project`, `原神`). Empty means all.
  List<String> get aiTaggingSeriesFilter =>
      getStringList(SettingKeys.aiTaggingSeriesFilterKey) ?? const [];

  set aiTaggingSeriesFilter(List<String> newValue) =>
      set(SettingKeys.aiTaggingSeriesFilterKey, newValue);
}
