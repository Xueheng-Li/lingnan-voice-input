import Foundation
import Testing
@testable import Voice2Text

@Suite("ASR Service Configuration Tests", .serialized)
struct ASRServiceConfigurationTests {

    private func makeDefaults() -> UserDefaults {
        let suiteName = "ASRServiceConfigurationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test("normalizedBaseURL strips known API suffixes and query state")
    func normalizedBaseURLStripsKnownSuffixes() throws {
        let url = try ASRService.normalizedBaseURL(
            from: "https://demo.example.com:8443/base/v1/audio/transcriptions?token=abc#frag"
        )

        #expect(url.absoluteString == "https://demo.example.com:8443/base")
    }

    @Test("validatedConfig preserves explicit custom base path")
    func validatedConfigPreservesCustomBasePath() throws {
        let defaults = makeDefaults()
        defaults.set("https://demo.example.com:8443/asr", forKey: ASRService.defaultsKey)

        let config = try ASRService.validatedConfig(from: defaults)

        #expect(config.baseURL.absoluteString == "https://demo.example.com:8443/asr")
        #expect(config.transcriptionURL.absoluteString == "https://demo.example.com:8443/asr/v1/audio/transcriptions")
        #expect(config.healthURL.absoluteString == "https://demo.example.com:8443/asr/v1/models")
    }

    @Test("validatedConfig throws for invalid persisted base URL instead of silently falling back")
    func validatedConfigRejectsInvalidStoredValue() {
        let defaults = makeDefaults()
        defaults.set("192.0.2.10:8990", forKey: ASRService.defaultsKey)

        do {
            _ = try ASRService.validatedConfig(from: defaults)
            Issue.record("Expected invalid persisted ASR base URL to throw")
        } catch let error as ASRService.ASRError {
            guard case .invalidBaseURL(let rawValue) = error else {
                Issue.record("Expected invalidBaseURL error, got \(error)")
                return
            }
            #expect(rawValue == "192.0.2.10:8990")
        } catch {
            Issue.record("Expected ASRError, got \(error)")
        }
    }

    @Test("config fallback keeps default endpoint for legacy callers")
    func configFallbackStillUsesDefaultEndpoint() {
        let defaults = makeDefaults()
        defaults.set("192.0.2.10:8990", forKey: ASRService.defaultsKey)

        let config = ASRService.config(from: defaults)

        #expect(config.baseURL == ASRService.defaultBaseURL)
    }

    @Test("currentEndpointSummary surfaces invalid raw value")
    func currentEndpointSummarySurfacesInvalidRawValue() {
        let defaults = makeDefaults()
        defaults.set("192.0.2.10:8990", forKey: ASRService.defaultsKey)

        let summary = ASRService.currentEndpointSummary(from: defaults)

        #expect(summary.contains("配置无效"))
        #expect(summary.contains("192.0.2.10:8990"))
    }

    @Test("menu summary truncates long invalid raw value without hiding invalid state")
    func currentEndpointMenuSummaryTruncatesLongInvalidRawValue() {
        let defaults = makeDefaults()
        defaults.set(
            "not-a-url-value-that-is-way-too-long-for-a-compact-menu-bar-summary.example.invalid/path/segment",
            forKey: ASRService.defaultsKey
        )

        let summary = ASRService.currentEndpointMenuSummary(from: defaults)

        #expect(summary.contains("配置无效"))
        #expect(summary.contains("…"))
        #expect(summary.count < 80)
    }

    @Test("standard defaults are ignored for ASR base URL while running tests")
    func standardDefaultsDoNotPolluteRuntimeCallsDuringTests() throws {
        UserDefaults.standard.set("192.0.2.10:8990", forKey: ASRService.defaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: ASRService.defaultsKey) }

        #expect(ASRService.storedBaseURLString() == nil)

        let config = try ASRService.validatedConfig()
        #expect(config.baseURL == ASRService.defaultBaseURL)
    }

    @Test("endpoint label identifies local loopback ASR port as local")
    func endpointLabelIdentifiesLocalASRPort() {
        let localURL = URL(string: "http://127.0.0.1:19527")!
        #expect(ASRService.endpointLabel(for: localURL) == "本地")
    }
}

@Suite("Local ASR Endpoint Switch Tests", .serialized)
struct LocalASREndpointSwitchTests {

    private func makeDefaults() -> UserDefaults {
        let suiteName = "LocalASREndpointSwitchTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test("switching to local preserves previous endpoint and restore returns to it")
    func switchingToLocalPreservesPreviousEndpoint() {
        let defaults = makeDefaults()
        defaults.set("http://192.0.2.10:8990", forKey: ASRService.defaultsKey)

        LocalASRServiceManager.switchToLocalEndpoint(in: defaults)
        #expect(LocalASRServiceManager.isLocalEndpointSelected(in: defaults))
        #expect(LocalASRServiceManager.hasPreviousEndpoint(in: defaults))

        LocalASRServiceManager.restorePreviousEndpoint(in: defaults)
        #expect(defaults.string(forKey: ASRService.defaultsKey) == "http://192.0.2.10:8990")
        #expect(!LocalASRServiceManager.hasPreviousEndpoint(in: defaults))
    }

    @Test("switching from default to local restores back to default endpoint")
    func restoringWithoutCustomPreviousEndpointFallsBackToDefault() {
        let defaults = makeDefaults()

        LocalASRServiceManager.switchToLocalEndpoint(in: defaults)
        #expect(LocalASRServiceManager.isLocalEndpointSelected(in: defaults))
        #expect(LocalASRServiceManager.hasPreviousEndpoint(in: defaults))

        LocalASRServiceManager.restorePreviousEndpoint(in: defaults)
        #expect(defaults.string(forKey: ASRService.defaultsKey) == nil)
        #expect(!LocalASRServiceManager.hasPreviousEndpoint(in: defaults))
    }

    @Test("log status detail surfaces dependency and loading hints")
    func logStatusDetailSurfacesHints() {
        // Service migrated qwen_asr → MLX (mlx_audio); assert the currently-handled dependency hint.
        #expect(LocalASRServiceManager.statusDetail(from: "ModuleNotFoundError: No module named 'mlx_audio'") == "缺少 Python 依赖 mlx-audio，请在 sci 环境安装: pip install mlx-audio[stt]")
        #expect(LocalASRServiceManager.statusDetail(from: "Fetching 2 files: 0%|") == "首次加载模型中，正在下载权重…")
    }

    @Test("ps output parser identifies existing local ASR pid")
    func psOutputParserIdentifiesExistingPID() {
        // Build the fixture with the SAME auto-detected conda python path the matcher requires,
        // so this passes regardless of anaconda3/miniconda3/miniforge3 on the host.
        let output = """
          42714 \(LocalASRServiceManager.condaPython) -m uvicorn server:app --host 127.0.0.1 --port 19527 --log-level info
          50000 /usr/bin/python other.py
        """
        #expect(LocalASRServiceManager.matchingLocalASRPID(in: output) == 42714)
    }
}
