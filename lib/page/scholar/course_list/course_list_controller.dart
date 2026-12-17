import 'package:get/get.dart';

import 'package:celechron/model/semester.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/model/course.dart';

class CourseListController extends GetxController {
  final _scholar = Get.find<Rx<Scholar>>(tag: 'scholar');
  final RxnString selectedName;

  CourseListController({required String initialName, RxnString? selectedName})
    : selectedName = selectedName ?? RxnString(initialName);

  Semester get semester => _scholar.value.semesterNamed(selectedName.value);
  List<Semester> get semesters => _scholar.value.semesters;

  List<Course> get courses => semester.courses.values.toList();
}
