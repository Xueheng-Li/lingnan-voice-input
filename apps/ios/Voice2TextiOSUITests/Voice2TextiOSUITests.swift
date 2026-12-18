import XCTest

final class Voice2TextiOSUITests: XCTestCase {
    let app = XCUIApplication()

    private let thoughtDiarySeed = """
    {
      "insights":[
        {
          "id":"51111111-1111-1111-1111-111111111111",
          "threadID":"11111111-1111-1111-1111-111111111111",
          "threadStableKey":"product-direction",
          "sourceIDs":["31111111-1111-1111-1111-111111111111","41111111-1111-1111-1111-111111111111"],
          "occurredAt":"2026-03-10T09:30:00Z",
          "kind":"turningPoint",
          "importanceScore":0.95,
          "confidence":0.82,
          "title":"准备把语音备忘和会议记录收束成统一思想入口",
          "summary":"这周反复提到要把语音备忘和会议记录收束成统一的思想入口。",
          "evidenceText":"这周反复提到要把语音备忘和会议记录收束成统一的思想入口。",
          "outcome":"决定以里程碑时间线作为思想日记首页。",
          "nextStep":"继续细化时间尺度和详情信息层级。"
        },
        {
          "id":"52222222-2222-2222-2222-222222222222",
          "threadID":"11111111-1111-1111-1111-111111111111",
          "threadStableKey":"product-direction",
          "sourceIDs":["51111111-1111-1111-1111-111111111111"],
          "occurredAt":"2026-03-10T13:00:00Z",
          "kind":"insight",
          "importanceScore":0.76,
          "confidence":0.71,
          "title":"确认首页默认采用周尺度呈现主要里程碑",
          "summary":"为了避免首页重新变成列表，周尺度被设为默认视图。",
          "evidenceText":"为了避免首页重新变成列表，周尺度被设为默认视图。",
          "outcome":null,
          "nextStep":null
        },
        {
          "id":"53333333-3333-3333-3333-333333333333",
          "threadID":"11111111-1111-1111-1111-111111111111",
          "threadStableKey":"product-direction",
          "sourceIDs":["61111111-1111-1111-1111-111111111111"],
          "occurredAt":"2026-02-12T09:00:00Z",
          "kind":"problem",
          "importanceScore":0.42,
          "confidence":0.66,
          "title":"早期只是在不同页面上分散展示记录",
          "summary":"早期的记录仍分散在多个页面，难以形成连续回顾。",
          "evidenceText":"早期的记录仍分散在多个页面，难以形成连续回顾。",
          "outcome":null,
          "nextStep":null
        }
      ],
      "threads":[
        {
          "id":"11111111-1111-1111-1111-111111111111",
          "title":"准备产品方向调整",
          "summary":"这周反复提到要把语音备忘和会议记录收束成统一的思想入口。",
          "createdAt":"2026-02-12T09:00:00Z",
          "updatedAt":"2026-03-10T13:00:00Z",
          "milestoneIDs":["21111111-1111-1111-1111-111111111111","21111111-1111-1111-1111-222222222222","21111111-1111-1111-1111-333333333333"],
          "latestConclusion":"决定以里程碑时间线作为思想日记首页。",
          "nextStep":"继续细化时间尺度和详情信息层级。",
          "sourceCount":4
        }
      ],
      "milestones":[
        {
          "id":"21111111-1111-1111-1111-111111111111",
          "threadID":"11111111-1111-1111-1111-111111111111",
          "threadStableKey":"product-direction",
          "insightIDs":["51111111-1111-1111-1111-111111111111"],
          "anchorDate":"2026-03-10T09:30:00Z",
          "displayTitle":"准备把语音备忘和会议记录收束成统一思想入口",
          "subtitle":"转折",
          "kind":"turningPoint",
          "importanceScore":0.95,
          "confidence":0.82,
          "detailSummary":"这周反复提到要把语音备忘和会议记录收束成统一的思想入口。",
          "narrative":["此前：零散记录分散在不同模块里。","当前：决定把记录收束成统一思想入口。","随后：围绕时间线和详情层级继续重构。"],
          "outcome":"决定以里程碑时间线作为思想日记首页。",
          "nextStep":"继续细化时间尺度和详情信息层级。",
          "sourceIDs":["31111111-1111-1111-1111-111111111111","41111111-1111-1111-1111-111111111111"]
        },
        {
          "id":"21111111-1111-1111-1111-222222222222",
          "threadID":"11111111-1111-1111-1111-111111111111",
          "threadStableKey":"product-direction",
          "insightIDs":["52222222-2222-2222-2222-222222222222"],
          "anchorDate":"2026-03-10T13:00:00Z",
          "displayTitle":"确认首页默认采用周尺度呈现主要里程碑",
          "subtitle":"洞察",
          "kind":"insight",
          "importanceScore":0.76,
          "confidence":0.71,
          "detailSummary":"为了避免首页重新变成列表，周尺度被设为默认视图。",
          "narrative":["此前：日尺度过密，月尺度过稀。","当前：默认周尺度作为平衡方案。"],
          "outcome":null,
          "nextStep":null,
          "sourceIDs":["51111111-1111-1111-1111-111111111111"]
        },
        {
          "id":"21111111-1111-1111-1111-333333333333",
          "threadID":"11111111-1111-1111-1111-111111111111",
          "threadStableKey":"product-direction",
          "insightIDs":["53333333-3333-3333-3333-333333333333"],
          "anchorDate":"2026-02-12T09:00:00Z",
          "displayTitle":"早期只是在不同页面上分散展示记录",
          "subtitle":"问题",
          "kind":"problem",
          "importanceScore":0.42,
          "confidence":0.66,
          "detailSummary":"早期的记录仍分散在多个页面，难以形成连续回顾。",
          "narrative":["此前：记录只是分散保存在不同模块。"],
          "outcome":null,
          "nextStep":null,
          "sourceIDs":["61111111-1111-1111-1111-111111111111"]
        }
      ],
      "sources":[
        {
          "id":"31111111-1111-1111-1111-111111111111",
          "sourceType":"voiceMemo",
          "sourceRecordID":"31111111-1111-1111-1111-111111111111",
          "createdAt":"2026-03-10T09:30:00Z",
          "title":"语音备忘：统一思想入口",
          "summary":"这周反复提到要把语音备忘和会议记录收束成统一的思想入口。",
          "jumpDestination":"voiceMemoDetail",
          "isAvailable":false,
          "threadStableKey":"product-direction"
        },
        {
          "id":"41111111-1111-1111-1111-111111111111",
          "sourceType":"meeting",
          "sourceRecordID":"41111111-1111-1111-1111-111111111111",
          "createdAt":"2026-03-09T15:00:00Z",
          "title":"会议记录：时间线收束方案",
          "summary":"会议里又提到把零散记录汇总成可回看的时间线。",
          "jumpDestination":"meetingDetail",
          "isAvailable":false,
          "threadStableKey":"product-direction"
        },
        {
          "id":"51111111-1111-1111-1111-111111111111",
          "sourceType":"meeting",
          "sourceRecordID":"51111111-1111-1111-1111-111111111111",
          "createdAt":"2026-03-10T13:00:00Z",
          "title":"会议记录：周尺度默认展示",
          "summary":"为了避免首页重新变成列表，周尺度被设为默认视图。",
          "jumpDestination":"meetingDetail",
          "isAvailable":false,
          "threadStableKey":"product-direction"
        },
        {
          "id":"61111111-1111-1111-1111-111111111111",
          "sourceType":"voiceMemo",
          "sourceRecordID":"61111111-1111-1111-1111-111111111111",
          "createdAt":"2026-02-12T09:00:00Z",
          "title":"语音备忘：记录分散问题",
          "summary":"早期的记录仍分散在多个页面，难以形成连续回顾。",
          "jumpDestination":"voiceMemoDetail",
          "isAvailable":false,
          "threadStableKey":"product-direction"
        }
      ]
    }
    """

    private let thoughtDiaryLiveValidationSeed = """
    {
      "sources":[
        {
          "id":"71111111-1111-1111-1111-111111111111",
          "sourceType":"meeting",
          "sourceRecordID":"71111111-1111-1111-1111-111111111111",
          "createdAt":"2026-03-10T09:30:00Z",
          "title":"会议记录：需要点击前校验",
          "summary":"快照里看起来可用，但真实记录已经不存在。",
          "jumpDestination":"meetingDetail",
          "isAvailable":true,
          "threadStableKey":"product-direction"
        }
      ],
      "insights":[],
      "threads":[
        {
          "id":"81111111-1111-1111-1111-111111111111",
          "title":"来源校验",
          "summary":"验证详情页来源跳转前活体校验。",
          "createdAt":"2026-03-10T09:30:00Z",
          "updatedAt":"2026-03-10T09:30:00Z",
          "milestoneIDs":["91111111-1111-1111-1111-111111111111"],
          "latestConclusion":null,
          "nextStep":null,
          "sourceCount":1
        }
      ],
      "milestones":[
        {
          "id":"91111111-1111-1111-1111-111111111111",
          "threadID":"81111111-1111-1111-1111-111111111111",
          "threadStableKey":"product-direction",
          "insightIDs":[],
          "anchorDate":"2026-03-10T09:30:00Z",
          "displayTitle":"详情来源点击前校验",
          "subtitle":"洞察",
          "kind":"insight",
          "importanceScore":0.91,
          "confidence":0.82,
          "detailSummary":"先校验再导航，失效时就地降级。",
          "narrative":["当前：详情页来源需要在点击时再做一次活体校验。"],
          "outcome":null,
          "nextStep":null,
          "sourceIDs":["71111111-1111-1111-1111-111111111111"]
        }
      ]
    }
    """

    private let thoughtDiaryExpandedSourcesSeed = """
    {
      "sources":[
        {
          "id":"12111111-1111-1111-1111-111111111111",
          "sourceType":"voiceMemo",
          "sourceRecordID":"12111111-1111-1111-1111-111111111111",
          "createdAt":"2026-03-10T09:30:00Z",
          "title":"来源一",
          "summary":"第一条来源。",
          "jumpDestination":"voiceMemoDetail",
          "isAvailable":false,
          "threadStableKey":"expanded-sources"
        },
        {
          "id":"12222222-2222-2222-2222-222222222222",
          "sourceType":"meeting",
          "sourceRecordID":"12222222-2222-2222-2222-222222222222",
          "createdAt":"2026-03-10T09:20:00Z",
          "title":"来源二",
          "summary":"第二条来源。",
          "jumpDestination":"meetingDetail",
          "isAvailable":false,
          "threadStableKey":"expanded-sources"
        },
        {
          "id":"12333333-3333-3333-3333-333333333333",
          "sourceType":"voiceMemo",
          "sourceRecordID":"12333333-3333-3333-3333-333333333333",
          "createdAt":"2026-03-10T09:10:00Z",
          "title":"来源三",
          "summary":"第三条来源。",
          "jumpDestination":"voiceMemoDetail",
          "isAvailable":false,
          "threadStableKey":"expanded-sources"
        },
        {
          "id":"12444444-4444-4444-4444-444444444444",
          "sourceType":"meeting",
          "sourceRecordID":"12444444-4444-4444-4444-444444444444",
          "createdAt":"2026-03-10T09:00:00Z",
          "title":"来源四",
          "summary":"第四条来源。",
          "jumpDestination":"meetingDetail",
          "isAvailable":false,
          "threadStableKey":"expanded-sources"
        }
      ],
      "insights":[],
      "threads":[
        {
          "id":"13111111-1111-1111-1111-111111111111",
          "title":"来源渐进展开",
          "summary":"详情页默认折叠来源。",
          "createdAt":"2026-03-10T09:30:00Z",
          "updatedAt":"2026-03-10T09:30:00Z",
          "milestoneIDs":["14111111-1111-1111-1111-111111111111"],
          "latestConclusion":null,
          "nextStep":null,
          "sourceCount":4
        }
      ],
      "milestones":[
        {
          "id":"14111111-1111-1111-1111-111111111111",
          "threadID":"13111111-1111-1111-1111-111111111111",
          "threadStableKey":"expanded-sources",
          "insightIDs":[],
          "anchorDate":"2026-03-10T09:30:00Z",
          "displayTitle":"详情页来源渐进展开",
          "subtitle":"洞察",
          "kind":"insight",
          "importanceScore":0.91,
          "confidence":0.82,
          "detailSummary":"来源超过三条时先折叠，再按需展开。",
          "narrative":["当前：详情页先突出主叙事，再渐进展示更多来源。"],
          "outcome":null,
          "nextStep":null,
          "sourceIDs":[
            "12111111-1111-1111-1111-111111111111",
            "12222222-2222-2222-2222-222222222222",
            "12333333-3333-3333-3333-333333333333",
            "12444444-4444-4444-4444-444444444444"
          ]
        }
      ]
    }
    """

    private let thoughtDiaryPublishedProjectionSeed = """
    {
      "scale":"week",
      "generatedAt":"2026-03-10T14:00:00Z",
      "groups":[
        {
          "id":"week#2026-03-10",
          "bucketKey":"2026-03-10",
          "anchorDate":"2026-03-10T13:00:00Z",
          "dateLabel":"W11",
          "secondaryDateLabel":"3月10日",
          "items":[
            {
              "id":"15111111-1111-1111-1111-111111111111",
              "milestoneID":"21111111-1111-1111-1111-222222222222",
              "title":"确认首页默认采用周尺度呈现主要里程碑",
              "subtitle":"洞察",
              "anchorDate":"2026-03-10T13:00:00Z",
              "threadID":"11111111-1111-1111-1111-111111111111",
              "showsDate":true
            }
          ]
        }
      ],
      "milestoneIDs":[
        "21111111-1111-1111-1111-222222222222"
      ]
    }
    """

    private let todoSeed = """
    {
      "recommendations":[
        {
          "id":"a1111111-1111-1111-1111-111111111111",
          "stableKey":"todo-seed-1",
          "title":"给客户发送会议摘要",
          "normalizedTitle":"给客户发送会议摘要",
          "status":"new",
          "originKind":"meetingActionItem",
          "sourceReferences":[
            {
              "id":"b1111111-1111-1111-1111-111111111111",
              "sourceType":"meeting",
              "sourceRecordID":"c1111111-1111-1111-1111-111111111111",
              "thoughtDiaryThreadID":null,
              "thoughtDiaryMilestoneID":null,
              "sourceTitle":"客户同步会",
              "sourceDate":"2026-03-10T09:30:00Z",
              "summary":"跟进会议后的外发材料。"
            }
          ],
          "suggestedDate":"2026-03-12T00:00:00Z",
          "assignee":"我",
          "tags":["会议","客户"],
          "reason":"来自会议摘要中的行动项",
          "sourceFingerprint":"seed-fingerprint-1",
          "createdAt":"2026-03-11T09:30:00Z",
          "updatedAt":"2026-03-11T09:30:00Z"
        }
      ],
      "todos":[]
    }
    """

    private func hasElement(_ identifier: String) -> Bool {
        app.descendants(matching: .any)[identifier].exists
    }

    private func openThoughtDiaryFromHome() {
        app.tabBars.firstMatch.buttons["语音输入"].tap()
        XCTAssertTrue(app.navigationBars["语音输入"].waitForExistence(timeout: 3))
        let entryButton = app.buttons["HomeThoughtDiaryEntryButton"]
        XCTAssertTrue(entryButton.waitForExistence(timeout: 3))
        entryButton.tap()
        XCTAssertTrue(app.navigationBars["思想日记"].waitForExistence(timeout: 3))
    }

    @discardableResult
    private func waitForThoughtDiaryMilestoneNode(
        _ identifier: String,
        timeout: TimeInterval = 5
    ) -> XCUIElement {
        let node = app.descendants(matching: .any)[identifier]
        if node.waitForExistence(timeout: timeout) {
            return node
        }

        let timeline = app.descendants(matching: .any)["ThoughtDiaryTimelineView"]
        if timeline.exists {
            timeline.swipeUp()
            if node.waitForExistence(timeout: 2) {
                return node
            }
            timeline.swipeDown()
            _ = node.waitForExistence(timeout: 2)
        }

        return node
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app.launch()
    }

    // MARK: - Tab Bar Tests

    func testTabBarExists() throws {
        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 5), "Tab bar should exist")

        let voiceTab = tabBar.buttons["语音输入"]
        let todoTab = tabBar.buttons["待办"]
        let meetingTab = tabBar.buttons["会议录音"]
        let memoTab = tabBar.buttons["语音备忘"]
        let settingsTab = tabBar.buttons["设置"]

        XCTAssertTrue(voiceTab.exists, "Voice input tab should exist")
        XCTAssertTrue(todoTab.exists, "Todo tab should exist")
        XCTAssertTrue(meetingTab.exists, "Meeting recording tab should exist")
        XCTAssertTrue(memoTab.exists, "Voice memo tab should exist")
        XCTAssertTrue(settingsTab.exists, "Settings tab should exist")
        XCTAssertFalse(tabBar.buttons["More"].exists, "There should be no More tab")
    }

    func testTabNavigation() throws {
        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 5))

        tabBar.buttons["会议录音"].tap()
        XCTAssertTrue(app.navigationBars["会议录音"].waitForExistence(timeout: 3))

        tabBar.buttons["语音备忘"].tap()
        XCTAssertTrue(app.navigationBars["语音备忘"].waitForExistence(timeout: 3))

        tabBar.buttons["待办"].tap()
        XCTAssertTrue(app.navigationBars["待办"].waitForExistence(timeout: 3))

        tabBar.buttons["语音输入"].tap()
        XCTAssertTrue(app.navigationBars["语音输入"].waitForExistence(timeout: 3))

        tabBar.buttons["设置"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 3))
    }

    func testTodoTabCanImportRecommendation() throws {
        app.terminate()
        app.launchEnvironment["UITestTodoSeed"] = todoSeed
        app.launch()

        app.tabBars.firstMatch.buttons["待办"].tap()

        XCTAssertTrue(app.navigationBars["待办"].waitForExistence(timeout: 3))
        app.buttons["TodoInboxToolbarButton"].tap()
        // UUID.uuidString is uppercase in Swift, so the rendered identifier is uppercased.
        let recommendationToggle = app.buttons["TodoRecommendationToggle_A1111111-1111-1111-1111-111111111111"]
        XCTAssertTrue(recommendationToggle.waitForExistence(timeout: 3))
        recommendationToggle.tap()
        app.buttons["TodoRecommendationImportButton"].tap()
        let backButton = app.navigationBars.buttons.element(boundBy: 0)
        if backButton.exists {
            backButton.tap()
        }
        XCTAssertTrue(app.staticTexts["给客户发送会议摘要"].waitForExistence(timeout: 3))
    }

    func testThoughtDiaryTabShowsEmptyStateWithoutData() throws {
        app.terminate()
        app.launchEnvironment["UITestThoughtDiarySeed"] = "{\"sources\":[],\"insights\":[],\"milestones\":[],\"threads\":[]}"
        app.launch()

        openThoughtDiaryFromHome()
        XCTAssertTrue(app.descendants(matching: .any)["ThoughtDiaryV2EmptyState"].waitForExistence(timeout: 3))
    }

    func testThoughtDiaryTimelineShowsScaleControl() throws {
        app.terminate()
        app.launchEnvironment["UITestThoughtDiarySeed"] = thoughtDiarySeed
        app.launch()

        openThoughtDiaryFromHome()
        XCTAssertTrue(app.descendants(matching: .any)["ThoughtDiaryV2ScaleControl"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["周"].exists)
        XCTAssertTrue(app.buttons["日"].exists)
        XCTAssertTrue(app.buttons["月"].exists)
    }

    func testThoughtDiaryTimelinePrefersPublishedProjectionOverRuntimeGrouping() throws {
        app.terminate()
        app.launchEnvironment["UITestThoughtDiarySeed"] = thoughtDiarySeed
        app.launchEnvironment["UITestThoughtDiaryPublishedProjectionSeed"] = thoughtDiaryPublishedProjectionSeed
        app.launch()

        openThoughtDiaryFromHome()
        XCTAssertTrue(waitForThoughtDiaryMilestoneNode("ThoughtDiaryV2MilestoneNode_21111111-1111-1111-1111-222222222222").exists)
        XCTAssertFalse(app.descendants(matching: .any)["ThoughtDiaryV2MilestoneNode_21111111-1111-1111-1111-111111111111"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["ThoughtDiaryV2MilestoneNode_21111111-1111-1111-1111-333333333333"].exists)
    }

    func testThoughtDiaryTimelineCanOpenDetail() throws {
        app.terminate()
        app.launchEnvironment["UITestThoughtDiarySeed"] = thoughtDiarySeed
        app.launch()

        openThoughtDiaryFromHome()

        let firstNode = waitForThoughtDiaryMilestoneNode("ThoughtDiaryV2MilestoneNode_21111111-1111-1111-1111-111111111111")
        XCTAssertTrue(firstNode.exists)
        firstNode.tap()

        XCTAssertTrue(app.navigationBars["准备把语音备忘和会议记录收束成统一思想入口"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["这周反复提到要把语音备忘和会议记录收束成统一的思想入口。"].waitForExistence(timeout: 3))
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["演化脉络"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["此前：零散记录分散在不同模块里。"].waitForExistence(timeout: 3))
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["来源支撑"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["结论 / 下一步"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["已删除"].firstMatch.waitForExistence(timeout: 3))
    }

    func testThoughtDiaryMonthScaleIsSparserThanWeek() throws {
        app.terminate()
        app.launchEnvironment["UITestThoughtDiarySeed"] = thoughtDiarySeed
        app.launch()

        openThoughtDiaryFromHome()
        XCTAssertTrue(waitForThoughtDiaryMilestoneNode("ThoughtDiaryV2MilestoneNode_21111111-1111-1111-1111-111111111111").exists)
        XCTAssertTrue(waitForThoughtDiaryMilestoneNode("ThoughtDiaryV2MilestoneNode_21111111-1111-1111-1111-333333333333").exists)
        app.buttons["月"].tap()
        XCTAssertTrue(waitForThoughtDiaryMilestoneNode("ThoughtDiaryV2MilestoneNode_21111111-1111-1111-1111-111111111111").exists)
        XCTAssertFalse(app.descendants(matching: .any)["ThoughtDiaryV2MilestoneNode_21111111-1111-1111-1111-333333333333"].exists)
    }

    func testThoughtDiarySameDayMultipleMilestonesAppearInWeekView() throws {
        app.terminate()
        app.launchEnvironment["UITestThoughtDiarySeed"] = thoughtDiarySeed
        app.launch()

        openThoughtDiaryFromHome()
        XCTAssertTrue(waitForThoughtDiaryMilestoneNode("ThoughtDiaryV2MilestoneNode_21111111-1111-1111-1111-222222222222").exists)
        XCTAssertTrue(app.descendants(matching: .any)["ThoughtDiaryV2ClusterGroup_week#2026-03-10"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["ThoughtDiaryV2ClusterCount_week#2026-03-10"].exists)
    }

    func testThoughtDiarySourceLinkDegradesInPlaceWhenLiveValidationFails() throws {
        app.terminate()
        app.launchEnvironment["UITestThoughtDiarySeed"] = thoughtDiaryLiveValidationSeed
        app.launch()

        openThoughtDiaryFromHome()
        let node = waitForThoughtDiaryMilestoneNode("ThoughtDiaryV2MilestoneNode_91111111-1111-1111-1111-111111111111")
        XCTAssertTrue(node.exists)
        node.tap()

        let link = app.buttons["ThoughtDiarySourceLink_71111111-1111-1111-1111-111111111111"]
        XCTAssertTrue(link.waitForExistence(timeout: 3))
        link.tap()

        XCTAssertTrue(app.staticTexts["已删除"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.navigationBars["会议录音"].exists)
    }

    func testThoughtDiaryDetailSourcesCanExpandProgressively() throws {
        app.terminate()
        app.launchEnvironment["UITestThoughtDiarySeed"] = thoughtDiaryExpandedSourcesSeed
        app.launch()

        openThoughtDiaryFromHome()
        let node = waitForThoughtDiaryMilestoneNode("ThoughtDiaryV2MilestoneNode_14111111-1111-1111-1111-111111111111")
        XCTAssertTrue(node.exists)
        node.tap()

        let showMoreButton = app.buttons["ThoughtDiaryDetailShowMoreSourcesButton"]
        if showMoreButton.exists == false || showMoreButton.isHittable == false {
            app.swipeUp()
        }
        XCTAssertTrue(showMoreButton.waitForExistence(timeout: 3))
        if showMoreButton.isHittable == false {
            app.swipeUp()
        }
        XCTAssertFalse(app.staticTexts["来源四"].exists)
        showMoreButton.tap()

        XCTAssertTrue(app.staticTexts["来源四"].waitForExistence(timeout: 3))
    }

    func testThoughtDiaryDetailShowsRevisionHintWhenNewPublishedRevisionExists() throws {
        app.terminate()
        app.launchEnvironment["UITestThoughtDiarySeed"] = thoughtDiarySeed
        app.launchEnvironment["UITestThoughtDiaryPresentedRevisionID"] = "presented-revision-1"
        app.launchEnvironment["UITestThoughtDiaryCurrentPublishedRevisionID"] = "published-revision-2"
        app.launch()

        openThoughtDiaryFromHome()
        let node = waitForThoughtDiaryMilestoneNode("ThoughtDiaryV2MilestoneNode_21111111-1111-1111-1111-222222222222", timeout: 5)
        XCTAssertTrue(node.exists)
        node.tap()

        XCTAssertTrue(app.navigationBars["确认首页默认采用周尺度呈现主要里程碑"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["为了避免首页重新变成列表，周尺度被设为默认视图。"].waitForExistence(timeout: 3))
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["首页已有更新的时间线版本，返回列表后会自动接入。"].waitForExistence(timeout: 3))
    }

    // MARK: - Voice Input Tab Tests

    func testVoiceInputTab() throws {
        XCTAssertTrue(app.buttons["RecordButton"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["StatusText"].exists)
        XCTAssertTrue(app.switches["HomeKeyboardModeToggle"].exists)
    }

    func testStatsCardExists() throws {
        XCTAssertTrue(app.staticTexts["使用统计"].waitForExistence(timeout: 5))
    }

    func testVoiceInputTabDoesNotShowMigratedSettings() throws {
        XCTAssertTrue(app.switches["HomeKeyboardModeToggle"].exists)
        XCTAssertFalse(app.switches["SettingsAIRefineToggle"].exists)
        XCTAssertFalse(app.staticTexts["AI 润色"].exists)
    }

    func testSeededDictationHistoryAppearsOnHomeTab() throws {
        app.terminate()
        app.launchEnvironment["UITestDictationHistorySeed"] = """
        homeDictation|首页历史记录示例
        keyboardDictation|键盘历史记录示例
        """
        app.launch()

        XCTAssertTrue(app.staticTexts["最近转写"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["历史记录"].exists)
        XCTAssertTrue(app.staticTexts["2 条记录"].exists)
        XCTAssertTrue(app.staticTexts["首页历史记录示例"].exists)
    }

    func testSettingsTabUI() throws {
        app.tabBars.firstMatch.buttons["设置"].tap()

        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.switches["SettingsAIRefineToggle"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["SettingsLLMConfigRow"].exists)
        XCTAssertTrue(app.buttons["SettingsWebDAVConfigRow"].exists)
        XCTAssertTrue(app.buttons["SettingsWebDAVUploadNowButton"].exists)
        XCTAssertTrue(app.buttons["SettingsWebDAVRestoreButton"].exists)
        XCTAssertTrue(hasElement("SettingsWebDAVModuleSummaryCard"))
        XCTAssertFalse(app.switches["SettingsKeyboardModeToggle"].exists)
        XCTAssertFalse(app.switches["HomeKeyboardModeToggle"].exists)
        XCTAssertTrue(app.buttons["SettingsCheckConnectionButton"].exists)
        XCTAssertTrue(app.staticTexts["检查 ASR 转写服务"].exists)
        XCTAssertFalse(app.staticTexts["无操作自动关闭"].exists)
    }

    func testSettingsCanOpenTemplateAndLLMConfig() throws {
        app.tabBars.firstMatch.buttons["设置"].tap()

        app.buttons["SettingsTemplateRow"].tap()
        XCTAssertTrue(app.navigationBars["润色模板"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["SettingsTemplateSaveButton"].exists)

        app.buttons["返回"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 3))

        app.buttons["SettingsLLMConfigRow"].tap()
        XCTAssertTrue(app.navigationBars["AI 模型配置"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.textFields["LLMBaseURLField"].exists)
        XCTAssertTrue(app.textFields["LLMModelField"].exists)
        XCTAssertTrue(app.secureTextFields["LLMApiKeyField"].exists)
    }

    func testSettingsCanOpenWebDAVConfig() throws {
        app.tabBars.firstMatch.buttons["设置"].tap()

        app.buttons["SettingsWebDAVConfigRow"].tap()
        XCTAssertTrue(app.navigationBars["WebDAV 配置"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.textFields["WebDAVBaseURLField"].exists)
        XCTAssertTrue(app.textFields["WebDAVUsernameField"].exists)
        XCTAssertTrue(app.secureTextFields["WebDAVPasswordField"].exists)
        XCTAssertTrue(app.buttons["WebDAVCheckConnectionButton"].exists)
        XCTAssertTrue(app.buttons["WebDAVSaveButton"].exists)
        XCTAssertTrue(hasElement("WebDAVConfigurationStatusCard"))
        XCTAssertTrue(hasElement("WebDAVConfigurationSyncSummaryCard"))
    }

    func testWebDAVSaveKeepsStatusVisibleAfterSave() throws {
        app.tabBars.firstMatch.buttons["设置"].tap()

        app.buttons["SettingsWebDAVConfigRow"].tap()
        XCTAssertTrue(app.navigationBars["WebDAV 配置"].waitForExistence(timeout: 3))

        let suffix = UUID().uuidString.prefix(6)
        let baseURLField = app.textFields["WebDAVBaseURLField"]
        let usernameField = app.textFields["WebDAVUsernameField"]
        let passwordField = app.secureTextFields["WebDAVPasswordField"]

        XCTAssertTrue(baseURLField.waitForExistence(timeout: 3))
        baseURLField.tap()
        if let existing = baseURLField.value as? String, !existing.isEmpty, existing != "服务地址" {
            baseURLField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
        }
        baseURLField.typeText("https://example.com/dav-\(suffix)")

        usernameField.tap()
        if let existing = usernameField.value as? String, !existing.isEmpty, existing != "用户名" {
            usernameField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
        }
        usernameField.typeText("tester\(suffix)")

        passwordField.tap()
        passwordField.typeText("password123")

        app.buttons["WebDAVSaveButton"].tap()

        XCTAssertTrue(app.navigationBars["WebDAV 配置"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["WebDAVSaveButton"].exists)
        XCTAssertTrue(hasElement("WebDAVConfigurationStatusCard"))
    }

    func testSettingsUsesASRSpecificConnectionCopy() throws {
        app.tabBars.firstMatch.buttons["设置"].tap()

        XCTAssertTrue(app.buttons["SettingsCheckConnectionButton"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["检查 ASR 转写服务"].exists)
        XCTAssertTrue(app.staticTexts["验证语音转写服务是否可连接"].exists)
        XCTAssertFalse(app.staticTexts["检查连接"].exists)
    }

    // MARK: - Meeting Recording Tab Tests

    func testMeetingRecordTabUI() throws {
        app.tabBars.firstMatch.buttons["会议录音"].tap()

        let navBar = app.navigationBars["会议录音"]
        XCTAssertTrue(navBar.waitForExistence(timeout: 3), "Meeting recording nav bar should exist")

        let fab = app.buttons["MeetingVoiceFAB"]
        XCTAssertTrue(fab.waitForExistence(timeout: 3), "Meeting FAB should exist")

        let emptyText = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '暂无会议录音'"))
        let listExists = app.cells.firstMatch.waitForExistence(timeout: 2)

        XCTAssertTrue(emptyText.firstMatch.exists || listExists, "Should show empty state or meeting list")
    }

    func testMeetingRecordTabDoesNotShowDiarizationLabels() throws {
        XCUIDevice.shared.orientation = .portrait
        app.tabBars.firstMatch.buttons["会议录音"].tap()

        assertNoDiarizationLabels()
    }

    func testMeetingRecordTabDoesNotShowDiarizationLabelsInLandscape() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }

        app.tabBars.firstMatch.buttons["会议录音"].tap()

        assertNoDiarizationLabels()
    }

    private func assertNoDiarizationLabels(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars["会议录音"].waitForExistence(timeout: 3), file: file, line: line)
        XCTAssertFalse(app.staticTexts["说话人识别中"].exists, file: file, line: line)
        XCTAssertFalse(app.staticTexts["正在识别说话人..."].exists, file: file, line: line)
        XCTAssertFalse(app.staticTexts["准备说话人识别..."].exists, file: file, line: line)
        XCTAssertFalse(app.staticTexts["说话人识别完成"].exists, file: file, line: line)
        XCTAssertFalse(app.staticTexts["说话人识别失败"].exists, file: file, line: line)
    }

    // MARK: - Voice Memo Tests

    func testVoiceMemoSheetCriticalControlsExist() throws {
        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 5))

        tabBar.buttons["语音备忘"].tap()
        XCTAssertTrue(app.navigationBars["语音备忘"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["MemoVoiceFAB"].waitForExistence(timeout: 3))

        app.buttons["MemoVoiceFAB"].tap()

        let statusText = app.staticTexts["MemoStatusText"]
        let draftCard = app.otherElements["MemoDraftCard"]
        XCTAssertTrue(
            statusText.waitForExistence(timeout: 8) || draftCard.waitForExistence(timeout: 8),
            "Voice memo sheet should show a live status or draft card after opening"
        )

        let isInStableAutoStartState =
            draftCard.exists ||
            app.staticTexts["MemoRecordingTimer"].exists ||
            statusText.label.contains("准备录音") ||
            statusText.label.contains("录音中") ||
            statusText.label.contains("转写中")
        XCTAssertTrue(isInStableAutoStartState, "Voice memo sheet should auto-start into recording or transcribing state")
    }
}
