class CampusAlias {
  final String campusName;
  final List<String> aliases;

  const CampusAlias({
    required this.campusName,
    required this.aliases,
  });
}

class BuildingAlias {
  final String? campusName;
  final List<String> aliases;
  final String fullName;

  const BuildingAlias({
    this.campusName,
    required this.aliases,
    required this.fullName,
  });
}

/// 日历地点映射器
/// 将 zdbk 中的上课地址缩写转换为详细地址，避免日历/地图定位失败。
///
/// 教务网中的地址规范为：[校区+教学楼]-[教室]，如"紫金港西1-101"表示"紫金港西1教学楼-101教室"，详细地址为"浙江大学紫金港校区西一教学楼"。
/// 映射输出格式：原始文本, 具体楼宇地址
/// 例如："紫金港西1-101" → "紫金港西1-101, 浙江大学紫金港校区西一教学楼"
///
/// 可能存在不包含'-'符号的地址，目前已知存在这种情况的地址较少，且定位较为准确，因此可以直接保留原始字符串。
class CalendarLocationMapper {
  static const List<CampusAlias> _campusAliases = [
    CampusAlias(campusName: '紫金港', aliases: ['紫金港']),
    CampusAlias(campusName: '玉泉', aliases: ['玉泉']),
    CampusAlias(campusName: '西溪', aliases: ['西溪']),
    CampusAlias(campusName: '华家池', aliases: ['华家池']),
    CampusAlias(campusName: '之江', aliases: ['之江']),
    CampusAlias(campusName: '海宁', aliases: ['海宁', '国际校区']),
  ];

  /// 楼宇映射表：后续按这个数组持续补充即可。
  static const List<BuildingAlias> _buildingAliases = [
    // 紫金港
    // 东教
    BuildingAlias(campusName: '紫金港', aliases: ['东1'], fullName: '东一教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['东1A'], fullName: '东一教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['东1B'], fullName: '东一教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['东2'], fullName: '东二教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['东3'], fullName: '东三教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['东4'], fullName: '东四教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['东5'], fullName: '东五教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['东6'], fullName: '东六教学楼'),
    // 西教
    BuildingAlias(campusName: '紫金港', aliases: ['西1'], fullName: '西一教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['西2'], fullName: '西二教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['西3'], fullName: '西三教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['西3A'], fullName: '西三教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['西3B'], fullName: '西三教学楼'),
    // 北教
    BuildingAlias(campusName: '紫金港', aliases: ['北1'], fullName: '北一教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['北2'], fullName: '北二教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['北3'], fullName: '北三教学楼'),
    BuildingAlias(campusName: '紫金港', aliases: ['北4'], fullName: '北四教学楼'),
    // 其他
    BuildingAlias(campusName: '紫金港', aliases: ['蒙民伟'], fullName: '蒙民伟楼'),

    // 玉泉校区
    BuildingAlias(campusName: '玉泉', aliases: ['教1', '教一', '第1教学大楼'], fullName: '玉泉第一教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教2', '教二', '第2教学大楼'], fullName: '玉泉第二教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教3', '教三', '第3教学大楼'], fullName: '玉泉第三教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教4', '教四', '第4教学大楼'], fullName: '玉泉第四教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教5', '教五', '第5教学大楼'], fullName: '玉泉第五教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教6', '教六', '第6教学大楼'], fullName: '玉泉第六教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教7', '教七', '第7教学大楼'], fullName: '玉泉第七教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教8', '教八', '第8教学大楼'], fullName: '玉泉第八教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教9', '教九', '第9教学大楼'], fullName: '玉泉第九教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教10', '教十', '第10教学大楼'], fullName: '玉泉第十教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教11', '教十一', '第11教学大楼'], fullName: '玉泉第十一教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['教12', '教十二', '第12教学大楼'], fullName: '玉泉第十二教学大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['曹光彪', '曹楼'], fullName: '曹光彪大楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['永谦'], fullName: '永谦学生活动中心'),
    BuildingAlias(campusName: '玉泉', aliases: ['邵科馆'], fullName: '邵逸夫科学馆'),
    BuildingAlias(campusName: '玉泉', aliases: ['图书馆'], fullName: '玉泉图书馆'),
    BuildingAlias(campusName: '玉泉', aliases: ['电机楼', '电机工程楼'], fullName: '电机工程楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['物理楼'], fullName: '玉泉物理楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['化工楼'], fullName: '玉泉化工楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['建工楼'], fullName: '玉泉建工楼'),
    BuildingAlias(campusName: '玉泉', aliases: ['体育馆', '田径场'], fullName: '玉泉体育馆'),

    // 西溪校区
    BuildingAlias(campusName: '西溪', aliases: ['主楼', '教学主楼'], fullName: '西溪教学主楼'),
    BuildingAlias(campusName: '西溪', aliases: ['西一', '西1'], fullName: '西一教学楼'),
    BuildingAlias(campusName: '西溪', aliases: ['西二', '西2'], fullName: '西二教学楼'),
    BuildingAlias(campusName: '西溪', aliases: ['西三', '西3'], fullName: '西三教学楼'),
    BuildingAlias(campusName: '西溪', aliases: ['田家炳'], fullName: '田家炳书院'),
    BuildingAlias(campusName: '西溪', aliases: ['艺术楼'], fullName: '邵逸夫艺术楼'),
    BuildingAlias(campusName: '西溪', aliases: ['图书馆'], fullName: '西溪图书馆'),
    BuildingAlias(campusName: '西溪', aliases: ['体育馆'], fullName: '西溪体育馆'),

    // 华家池校区
    BuildingAlias(campusName: '华家池', aliases: ['中心南楼'], fullName: '华家池中心南楼'),
    BuildingAlias(campusName: '华家池', aliases: ['中心北楼'], fullName: '华家池中心北楼'),
    BuildingAlias(campusName: '华家池', aliases: ['东大楼'], fullName: '华家池东大楼'),
    BuildingAlias(campusName: '华家池', aliases: ['西大楼'], fullName: '华家池西大楼'),
    BuildingAlias(campusName: '华家池', aliases: ['教学楼'], fullName: '华家池教学楼'),
    BuildingAlias(campusName: '华家池', aliases: ['图书馆'], fullName: '华家池图书馆'),
    BuildingAlias(campusName: '华家池', aliases: ['体育馆'], fullName: '华家池体育馆'),

    // 之江校区
    BuildingAlias(campusName: '之江', aliases: ['主楼', '慎思堂'], fullName: '慎思堂'),
    BuildingAlias(campusName: '之江', aliases: ['钟楼'], fullName: '之江钟楼'),
    BuildingAlias(campusName: '之江', aliases: ['曾宪梓楼'], fullName: '曾宪梓楼'),
    BuildingAlias(campusName: '之江', aliases: ['1号楼'], fullName: '之江1号楼'),
    BuildingAlias(campusName: '之江', aliases: ['2号楼'], fullName: '之江2号楼'),
    BuildingAlias(campusName: '之江', aliases: ['3号楼'], fullName: '之江3号楼'),
    BuildingAlias(campusName: '之江', aliases: ['4号楼'], fullName: '之江4号楼'),
    BuildingAlias(campusName: '之江', aliases: ['5号楼'], fullName: '之江5号楼'),
    BuildingAlias(campusName: '之江', aliases: ['6号楼'], fullName: '之江6号楼'),
    BuildingAlias(campusName: '之江', aliases: ['7号楼'], fullName: '之江7号楼'),
    BuildingAlias(campusName: '之江', aliases: ['小礼堂'], fullName: '之江小礼堂'),
    BuildingAlias(campusName: '之江', aliases: ['图书馆'], fullName: '之江图书馆'),

    // 海宁国际校区
    BuildingAlias(campusName: '海宁', aliases: ['教学楼A', 'A楼', '1号教学楼'], fullName: '国际校区教学楼A'),
    BuildingAlias(campusName: '海宁', aliases: ['教学楼B', 'B楼', '2号教学楼'], fullName: '国际校区教学楼B'),
    BuildingAlias(campusName: '海宁', aliases: ['教学楼C', 'C楼', '3号教学楼'], fullName: '国际校区教学楼C'),
    BuildingAlias(campusName: '海宁', aliases: ['教学楼D', 'D楼', '4号教学楼'], fullName: '国际校区教学楼D'),
    BuildingAlias(campusName: '海宁', aliases: ['学术大讲堂'], fullName: '国际校区学术大讲堂'),
    BuildingAlias(campusName: '海宁', aliases: ['图书信息中心', '图书馆'], fullName: '国际校区图书信息中心'),
    BuildingAlias(campusName: '海宁', aliases: ['文理楼'], fullName: '国际校区文理楼'),
    BuildingAlias(campusName: '海宁', aliases: ['工科楼'], fullName: '国际校区工科楼'),
    BuildingAlias(campusName: '海宁', aliases: ['体育馆'], fullName: '国际校区体育馆'),
    BuildingAlias(campusName: '国际校区', aliases: ['教学楼A', 'A楼', '1号教学楼'], fullName: '国际校区教学楼A'),
    BuildingAlias(campusName: '国际校区', aliases: ['教学楼B', 'B楼', '2号教学楼'], fullName: '国际校区教学楼B'),
    BuildingAlias(campusName: '国际校区', aliases: ['教学楼C', 'C楼', '3号教学楼'], fullName: '国际校区教学楼C'),
    BuildingAlias(campusName: '国际校区', aliases: ['教学楼D', 'D楼', '4号教学楼'], fullName: '国际校区教学楼D'),
    BuildingAlias(campusName: '国际校区', aliases: ['学术大讲堂'], fullName: '国际校区学术大讲堂'),
    BuildingAlias(campusName: '国际校区', aliases: ['图书信息中心', '图书馆'], fullName: '国际校区图书信息中心'),
    BuildingAlias(campusName: '国际校区', aliases: ['文理楼'], fullName: '国际校区文理楼'),
    BuildingAlias(campusName: '国际校区', aliases: ['工科楼'], fullName: '国际校区工科楼'),
    BuildingAlias(campusName: '国际校区', aliases: ['体育馆'], fullName: '国际校区体育馆'),
  ];

  static String mapForCalendar(String? rawLocation) {
    if (rawLocation == null) return '';
    final raw = rawLocation.trim();
    if (raw.isEmpty) return '';

    final normalized = _normalizeDash(raw);
    final parts = _splitHeadAndRoom(normalized);

    String? mappedAddress;
    if (parts == null) {
      // 无房间号，直接映射整体
      mappedAddress = _mapHeadToFullAddress(normalized);
    } else {
      final head = parts.$1;
      if (head.isEmpty) return raw;

      final mappedHead = _mapHeadToFullAddress(head);
      if (mappedHead != null) {
        mappedAddress = mappedHead;
      }
    }

    if (mappedAddress == null) return raw;
    return '$normalized, $mappedAddress';
  }

  static String? _mapHeadToFullAddress(String head) {
    final campus = _matchCampus(head);
    if (campus == null) return null;

    final buildingRaw = _stripCampusAlias(head, campus).trim();
    if (buildingRaw.isEmpty) {
      return '浙江大学${campus.campusName}校区';
    }

    final buildingName = _mapBuildingName(campus.campusName, buildingRaw);
    return '浙江大学${campus.campusName}校区$buildingName';
  }

  static CampusAlias? _matchCampus(String raw) {
    for (final campus in _campusAliases) {
      for (final alias in campus.aliases) {
        if (raw.contains(alias)) return campus;
      }
    }
    return null;
  }

  static String _stripCampusAlias(String raw, CampusAlias campus) {
    var result = raw;
    for (final alias in campus.aliases) {
      result = result.replaceFirst(alias, '');
    }
    return result;
  }

  static String _mapBuildingName(String campusName, String buildingRaw) {
    // 映射表
    for (final item in _buildingAliases) {
      if (item.campusName != null && item.campusName != campusName) continue;
      if (item.aliases.contains(buildingRaw)) return item.fullName;
    }

    // 未命中，保留原始文本
    return buildingRaw;
  }

  static (String, String)? _splitHeadAndRoom(String raw) {
    final dashIndex = raw.indexOf('-');
    if (dashIndex == -1) return null;
    final head = raw.substring(0, dashIndex).trim();
    final room = raw.substring(dashIndex + 1).trim();
    return (head, room);
  }

  static String _normalizeDash(String raw) {
    return raw
        .replaceAll('－', '-')
        .replaceAll('—', '-')
        .replaceAll('–', '-')
        .replaceAll('−', '-');
  }
}
