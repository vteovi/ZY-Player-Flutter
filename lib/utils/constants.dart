/// 全局常量
class AppConstants {
  static const String appName = 'ZY Player';

  // 首页分类栏曾有一张硬编码屏蔽名单（电影 / 电影片 / 电视剧 / 连续剧 /
  // 综艺 / 动漫），1.44.2 起已删除：采集站的分类本来就该原样显示，藏掉
  // 主流分类会让首页缺一大块（实测 ys.cxkjg.cn 接口给 9 个只剩 6 栏）。

  // 1.55.0 起不再内置任何视频源：原来 `assets/data/init_site.json` 里的 11 个
  // 采集接口随版本发出去，既不方便维护，站点挂掉后也只会让新用户以为「软件坏了」。
  // 现在全新安装是空源，首页给引导按钮，由用户自己导入配置 / 手动添加接口。
  static const String defaultSettingAsset = 'assets/data/init_setting.json';
}
