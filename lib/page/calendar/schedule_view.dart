import 'dart:math';

import 'package:celechron/utils/tuple.dart';
import 'package:celechron/model/session.dart';
import 'package:celechron/design/components/ael_components.dart';
import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/page/scholar/course_schedule/course_card.dart';
import 'package:celechron/page/calendar/calendar_controller.dart';
import 'package:flutter/cupertino.dart';
import 'package:get/get.dart';

class ScheduleView extends StatelessWidget {
  final CalendarController controller;

  const ScheduleView({super.key, required this.controller});

  Widget _courseSchedule(BuildContext context, double gridHeight) {
    final colors = AelTheme.colorsOf(context);
    const List<String> courseStartTime = [
      "08:00",
      "08:50",
      "10:00",
      "10:50",
      "11:40",
      "13:25",
      "14:15",
      "15:05",
      "16:15",
      "17:05",
      "18:50",
      "19:40",
      "20:30",
    ];
    final weekdayStyle = TextStyle(
      color: colors.textSecondary,
      fontSize: 13.5,
      fontWeight: FontWeight.w600,
    );
    return AelSectionCard(
      padding: const EdgeInsets.fromLTRB(10, 14, 10, 12),
      child: Column(
        children: [
          Row(
            children: [
              const Spacer(flex: 1),
              for (final dayLabel in const ['一', '二', '三', '四', '五', '六', '日'])
                Expanded(
                  flex: 2,
                  child: Center(child: Text(dayLabel, style: weekdayStyle)),
                ),
            ],
          ),
          const SizedBox(height: 4),
          SizedBox(
            height: gridHeight,
            child: Obx(() {
              final semester = controller.getCurrentSemester();
              if (semester == null) {
                return Center(
                  child: Text(
                    '当前不在学期内',
                    style: TextStyle(
                      color: colors.textSecondary,
                      fontSize: 15.5,
                    ),
                  ),
                );
              }

              final isFirstHalf = controller.isFirstHalfSemester(semester);
              final preferredHalfTag = isFirstHalf
                  ? (semester.name.contains('春夏') ? 'spring' : 'autumn')
                  : (semester.name.contains('春夏') ? 'summer' : 'winter');
              final sessionsByDayOfWeek = isFirstHalf
                  ? semester.firstHalfTimetable
                  : semester.secondHalfTimetable;

              return Row(
                children: [
                  Expanded(
                    flex: 1,
                    child: Column(
                      children: [
                        for (var i = 1; i <= 13; i++)
                          Expanded(
                            child: Center(
                              child: Column(
                                children: [
                                  FittedBox(
                                    fit: BoxFit.fitWidth,
                                    child: Text(
                                      courseStartTime[i - 1],
                                      style: TextStyle(
                                        color: colors.textTertiary,
                                        fontSize: 10,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    i.toString(),
                                    style: TextStyle(
                                      color: colors.textPrimary,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 13.5,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  for (var i = 1; i <= 6; i++)
                    Expanded(
                      flex: 2,
                      child: LayoutBuilder(
                        builder: (context, constraints) => Stack(
                          children: [
                            Column(
                              children: [
                                for (var j = 1; j <= 12; j++)
                                  Expanded(child: Container()),
                                Expanded(child: Container()),
                              ],
                            ),
                            ..._buildCourseScheduleByDayOfWeek(
                              sessionsByDayOfWeek,
                              i,
                              constraints,
                              semesterName: semester.name,
                              preferredHalfTag: preferredHalfTag,
                            ),
                          ],
                        ),
                      ),
                    ),
                  Expanded(
                    flex: 2,
                    child: LayoutBuilder(
                      builder: (context, constraints) => Stack(
                        children: [
                          Column(
                            children: [
                              for (var j = 1; j <= 12; j++)
                                Expanded(child: Container()),
                              Expanded(child: Container()),
                            ],
                          ),
                          ..._buildCourseScheduleByDayOfWeek(
                            sessionsByDayOfWeek,
                            7,
                            constraints,
                            semesterName: semester.name,
                            preferredHalfTag: preferredHalfTag,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              );
            }),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildCourseScheduleByDayOfWeek(
    List<List<Session>> sessionsByDayOfWeek,
    int day,
    BoxConstraints constraints, {
    required String semesterName,
    String? preferredHalfTag,
  }) {
    List<Tuple<int, int>> period = [];
    for (var i = 1; i <= 13; i++) {
      period.add(Tuple(i, i));
    }
    for (var s in sessionsByDayOfWeek[day]) {
      int sl = s.time.first, sr = s.time.last;
      int xl = sl, xr = sr;
      for (var i in period) {
        if (!(i.item2 < sl || sr < i.item1)) {
          xl = min(xl, i.item1);
          xr = max(xr, i.item2);
        }
      }
      period.removeWhere((x) => xl <= x.item1 && x.item2 <= xr);
      period.add(Tuple(xl, xr));
    }
    List<List<Session>> sessionList = [];
    for (var _ in period) {
      sessionList.add([]);
    }
    for (var s in sessionsByDayOfWeek[day]) {
      int sl = s.time.first, sr = s.time.last;
      for (int i = 0; i < period.length; i++) {
        if (!(period[i].item2 < sl || sr < period[i].item1)) {
          bool added = false;
          for (var t in sessionList[i]) {
            if (t.id == s.id && t.name == s.name) {
              added = true;
              Set<int> timeSet = Set.from(t.time);
              timeSet.addAll(s.time);
              t.time = List.from(timeSet);
              t.time.sort();
              break;
            }
          }
          if (!added) {
            sessionList[i].add(Session.fromJson(s.toJson()));
          }
        }
      }
    }

    List<Widget> cardList = [];
    for (int i = 0; i < period.length; i++) {
      if (sessionList[i].isNotEmpty) {
        cardList.add(
          Positioned.fromRelativeRect(
            rect: RelativeRect.fromLTRB(
              0,
              (period[i].item1 - 1) * constraints.maxHeight / 13,
              0,
              (13 - period[i].item2) * constraints.maxHeight / 13,
            ),
            child: SessionCard(
              sessionList: sessionList[i],
              hideInfomation: false,
              semesterName: semesterName,
              preferredHalfTag: preferredHalfTag,
            ),
          ),
        );
      }
    }

    return cardList;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final availH = constraints.maxHeight.isFinite
            ? constraints.maxHeight - 88
            : 560.0;
        final gridHeight = max(560.0, min(availH, 860.0));
        return SingleChildScrollView(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              AelSpacing.pageHorizontal,
              AelSpacing.xs,
              AelSpacing.pageHorizontal,
              MediaQuery.paddingOf(context).bottom + 20,
            ),
            child: AelConstrainedWidth(
              maxWidth: AelBreakpointSpec.maxWideContentWidth,
              child: _courseSchedule(context, gridHeight),
            ),
          ),
        );
      },
    );
  }
}
