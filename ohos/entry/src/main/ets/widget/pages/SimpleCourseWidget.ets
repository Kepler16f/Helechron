let storageSimpleCourse = new LocalStorage();

@Entry(storageSimpleCourse)
@Component
struct SimpleCourseWidget {
  @LocalStorageProp('courseName') courseName: string = '今日暂无课程';
  @LocalStorageProp('courseTime') courseTime: string = '';
  @LocalStorageProp('courseLocation') courseLocation: string = '';
  @LocalStorageProp('courseTeacher') courseTeacher: string = '';
  @LocalStorageProp('courseStatus') courseStatus: string = '全部结课';
  @LocalStorageProp('courseStatusColor') courseStatusColor: string = '#6B7280';
  @LocalStorageProp('statusBadgeBg') statusBadgeBg: string = '#1A6B7280';
  @LocalStorageProp('accentColor') accentColor: string = '#007AFF';
  @LocalStorageProp('courseDate') courseDate: string = '';
  @LocalStorageProp('hasCourse') hasCourse: string = '0';

  build() {
    Column() {
      // 顶部：合并状态胶囊与日期标签，释放中部视觉与字号空间
      Row({ space: 6 }) {
        Row({ space: 5 }) {
          Circle({ width: 6, height: 6 })
            .fill(this.courseStatusColor)
          Text(this.courseStatus)
            .fontSize(12.5)
            .maxFontSize(13)
            .minFontSize(10.5)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.courseStatusColor)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .padding({ left: 8, right: 9, top: 3.5, bottom: 3.5 })
        .borderRadius(99)
        .backgroundColor(this.statusBadgeBg)
        .alignItems(VerticalAlign.Center)
        .constraintSize({ maxWidth: this.hasCourse === '1' && this.courseDate.length > 0 ? '68%' : '100%' })

        Blank()

        if (this.hasCourse === '1' && this.courseDate.length > 0) {
          Text(this.courseDate)
            .fontSize(11.5)
            .maxFontSize(12)
            .minFontSize(10)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.widget_text_secondary'))
            .maxLines(1)
            .padding({ left: 8, right: 8, top: 3.5, bottom: 3.5 })
            .borderRadius(99)
            .backgroundColor($r('app.color.widget_tonal_surface'))
        } else {
          Text('Helechron')
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.widget_text_tertiary'))
            .maxLines(1)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 中部主标题区：自适应居中排布，大字号支持最多两行完整展示课程名称
      Column() {
        Text(this.courseName)
          .fontSize(17.5)
          .maxFontSize(18.5)
          .minFontSize(13.5)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.widget_text_primary'))
          .lineHeight(22)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
      .padding({ top: 3, bottom: 3 })

      // 底部 Tonal 信息子块：教室独占整行且大字号优先展示，不被教师名挤压遮挡
      if (this.hasCourse === '1') {
        Column({ space: 4 }) {
          if (this.courseTime.length > 0) {
            Row({ space: 6 }) {
              Column()
                .width(3.5)
                .height(13)
                .borderRadius(2)
                .backgroundColor(this.courseStatusColor)
              Text(this.courseTime)
                .fontSize(13.5)
                .maxFontSize(14)
                .minFontSize(11.5)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.widget_text_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }

          if (this.courseLocation.length > 0 || this.courseTeacher.length > 0) {
            Text(this.courseLocation.length > 0 ? this.courseLocation : this.courseTeacher)
              .fontSize(13)
              .maxFontSize(13.5)
              .minFontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.courseLocation.length > 0
                ? $r('app.color.widget_text_primary')
                : $r('app.color.widget_text_secondary'))
              .lineHeight(17)
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
          }
        }
        .width('100%')
        .padding({ left: 9, right: 9, top: 7, bottom: 7 })
        .borderRadius(12)
        .backgroundColor($r('app.color.widget_tonal_surface'))
      } else {
        Row({ space: 6 }) {
          Circle({ width: 5, height: 5 })
            .fill(this.accentColor)
          Text('享受轻松的课余时光')
            .fontSize(12.5)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.widget_text_secondary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 9, right: 9, top: 8, bottom: 8 })
        .borderRadius(12)
        .backgroundColor($r('app.color.widget_tonal_surface'))
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .height('100%')
    .padding(11)
    .backgroundColor($r('app.color.widget_background'))
    .borderRadius(20)
    .onClick(() => {
      postCardAction(this, {
        action: 'router',
        abilityName: 'EntryAbility',
        params: {
          target: 'scholar'
        }
      });
    })
  }
}
