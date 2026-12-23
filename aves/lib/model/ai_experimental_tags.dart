/// Character additions bundled with the experimental lab build.
///
/// The shipped WD14 label table does not know every recent Touhou character,
/// and its Chinese name table is missing several older ones. Keeping these
/// entries here lets the test build present them in Chinese and lets the
/// local prototype learner publish them as normal `角色|English Name` tags.
typedef ExperimentalCharacter = ({
  String english,
  String chinese,
  List<String> series,
});

const List<ExperimentalCharacter> aiExperimentalCharacters = [
  // Touhou 18: Unconnected Marketeers (虹龙洞).
  (english: 'Goutokuji Mike', chinese: '豪德寺三花', series: ['东方Project']),
  (english: 'Yamashiro Takane', chinese: '山城高岭', series: ['东方Project']),
  (english: 'Komakusa Sannyo', chinese: '驹草山如', series: ['东方Project']),
  (english: 'Tamatsukuri Misumaru', chinese: '玉造魅须丸', series: ['东方Project']),
  (english: 'Kudamaki Tsukasa', chinese: '菅牧典', series: ['东方Project']),
  (english: 'Iizunamaru Megumu', chinese: '饭纲丸龙', series: ['东方Project']),
  (english: 'Tenkyuu Chimata', chinese: '天弓千亦', series: ['东方Project']),
  (english: 'Himemushi Momoyo', chinese: '姬虫百百世', series: ['东方Project']),
  // Touhou 20: Fossilized Wonders (锦上京).
  (english: 'Chirizuka Ubame', chinese: '尘塚姥芽', series: ['东方Project']),
  (english: 'Houjuu Chimi', chinese: '封兽魑魅', series: ['东方Project']),
  (english: 'Michigami Nareko', chinese: '道神驯子', series: ['东方Project']),
  (english: 'Asama Yuiman', chinese: '维缦·浅间', series: ['东方Project']),
  (english: 'Iwanaga Ariya', chinese: '磐永阿梨夜', series: ['东方Project']),
  (english: 'Watari Nina', chinese: '渡里妮娜', series: ['东方Project']),
];

final Map<String, String> aiExperimentalCharacterTagZh = {
  for (final character in aiExperimentalCharacters)
    character.english: character.chinese,
};

final Map<String, String> aiExperimentalCharacterTagEnglish = {
  for (final character in aiExperimentalCharacters)
    character.chinese: character.english,
};

final Map<String, List<String>> aiExperimentalCharacterSeries = {
  for (final character in aiExperimentalCharacters)
    character.english: character.series,
};

/// Broad source groups offered by the experimental character filter.
const List<String> aiCharacterSeriesOptions = [
  '东方Project',
  '原神',
  '蔚蓝档案',
  'Fate',
  'VOCALOID',
  '崩坏3',
  '明日方舟',
  '赛马娘',
  '偶像大师',
  'Love Live!',
  '舰队Collection',
  '碧蓝航线',
  'hololive',
  '宝可梦',
  '少女前线',
  '碧蓝幻想',
  '公主连结',
  '其他',
];
