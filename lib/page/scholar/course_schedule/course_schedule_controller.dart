import 'package:celechron/model/semester.dart';
import 'package:celechron/model/session.dart';
import 'package:get/get.dart';
import 'package:celechron/model/scholar.dart';

class CourseScheduleController extends GetxController {
  final _scholar = Get.find<Rx<Scholar>>(tag: 'scholar');
  final RxnString selectedName;
  late final RxBool firstOrSecondSemester;
  RxBool hideCourseInfomation = false.obs;

  Semester get semester => _scholar.value.semesterNamed(selectedName.value);
  List<Semester> get semesters => _scholar.value.semesters;

  CourseScheduleController({
    required String initialName,
    required bool initialFirstOrSecondSemester,
    required bool initialHideCourseInfomation,
    RxnString? selectedName,
  }) : selectedName = selectedName ?? RxnString(initialName) {
    firstOrSecondSemester = initialFirstOrSecondSemester.obs;
    hideCourseInfomation = initialHideCourseInfomation.obs;
  }

  List<List<Session>> get sessionsByDayOfWeek => firstOrSecondSemester.value
      ? semester.firstHalfTimetable
      : semester.secondHalfTimetable;
}
