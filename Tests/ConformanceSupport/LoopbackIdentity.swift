import Foundation
import Network
import Security

/// Self-signed certificates and keys made for these tests alone, as PKCS #12 with the password "test".
/// They name `loopback.test` and are valid until 2126.
package enum LoopbackIdentity: String, Sendable {
    case first = """
        MIIDigIBAzCCA1AGCSqGSIb3DQEHAaCCA0EEggM9MIIDOTCCAi8GCSqGSIb3DQEHBqCCAiAwggIcAgEAMIICFQYJKoZIhvcNAQcB\
        MBwGCiqGSIb3DQEMAQMwDgQIZKohFH5dM50CAggAgIIB6JTfh3lc6V+Za5GiPy1eNSYT0sGICr3MGaoRuocz3i8u8Yk92GUEVB8f\
        zps8TZfncRpcjMj4WFIq8Zmfh4xPGTd/cfNLUB/bHjI+e0iDilyQmAf/rvc77iPNpX/EUdWBWQFbjYlVlkCDUGwuVQTa+1zgRe5b\
        SIhymvopP/4bwqB1EQQJHxfB9QVEq5X7zIf8M6T1RGXIHb+tas7GgO0O0+5KPPDys5VEgkENFWABHLUTTb8mkt3ucaPC9y8XpowU\
        U++HakXV6f+SMAgYUtR7Q9oev8ZM2MkNU0p8J3S0U1CDjh3Ne5tO/cHFbfvBgvAy2NvNEWkxBfFgGAjv2Gvd2Amxf61RWKDvXbfk\
        q4vR7qX5lwvEpAvFiSI48psw4YgIyKexVOMP7kiUNzsoBQtG7xcg7FEluP5nsk/V7CzEXLOzY1sZyxzRvUYWuGJqjgXCxIwgeuLK\
        RX045ljxS7WQVwFCEqMcpstc69Tkh5Y6EtPH3ZUhKalovo98w5FZZAoZXqYM6uk/+QqLFVy7WhWqnuBgIJAoDd2iBkpdrgMxkCH7\
        YcGa3F77EZW1EfaCbIOe4NcVFl7pXC+3wmPBjOlTZEuV3Iw/ebs174Onjl/D7TBWYp0v5X1DYYJ/CGOw5txDLpEvgjJuBEEJMIIB\
        AgYJKoZIhvcNAQcBoIH0BIHxMIHuMIHrBgsqhkiG9w0BDAoBAqCBtDCBsTAcBgoqhkiG9w0BDAEDMA4ECAW0mucAQOm6AgIIAASB\
        kI7ndau2Gq74A4jbPGU0MtVFgu3DFWZ3kjat6MrdmrWeAG+KrQaBALPj7MDy3Syoq3h8YsYFeVsAI83ddNTFlLNL+I9WjPmQPt0g\
        nvqVel2qjLpzvhX4hPDTAJexC0ofrqQ7dilZF8h36EtAF25tkR3zM9y0lzIG5vg+LSIw08lX07FUo1CI2SBldPTUmf6g+DElMCMG\
        CSqGSIb3DQEJFTEWBBSVrtgi5vDtLd20+ujSONBc2HokODAxMCEwCQYFKw4DAhoFAAQUo4JBTJ6I9p3Y6+4+WzYCOy3Wvk8ECM1Y\
        9yUa+0U2AgIIAA==
        """
    case second = """
        MIIDigIBAzCCA1AGCSqGSIb3DQEHAaCCA0EEggM9MIIDOTCCAi8GCSqGSIb3DQEHBqCCAiAwggIcAgEAMIICFQYJKoZIhvcNAQcB\
        MBwGCiqGSIb3DQEMAQMwDgQImPVLpo5vmhsCAggAgIIB6L8RNPaGhb9bzX4gQ2EFTUR+zmyo+jjFWJsMSfrzHCBOw1YJc/ivgYz0\
        BPlKAg9YVVA+xvJfQCZ9T/blx/vkojk3SdxzG0EmuMJWx4/Thm2bcexYjugsTt3Knr2RMc69koRdUYuED+rB2w/UUZFlUjb8kkhI\
        4yhDY0ZCIA83QMgXf8Q5KXd7yHewbF/fVqaVAYmjxSxzdB33OercpSkwMH4vB+w79HCzkxqxhe7IodDJRlSJysXXBfPsiDDfyBxq\
        /Gqfuk/1RigyXSGi3b57JdSLOYto5rCCwrvEWx2Krjwl2gz3OmIGcMiy9BPH1j5y5vpNkIqCoHruKhuE45IBS578OjhkFzoGbvLv\
        sjx8K06sWo55EnOePjN/tvXbXhsjWbyYrqM7wwvBZKEzeZf2/dqecoPoRwNTB7sNgB4PiXwlTxkJ7m/ylKv4AC0GsF5H6JmFX0gu\
        NGWub4MLwr9A6Og6gucbxYZ+m4GP7VTH9EbYIfy1hp6LTITw9Wcr7KhiFjo52Toj346jWq3e8y8o/lxH7rfUgdnnmf7DnmX7yjYg\
        RlsgXIN0+miY9wdZJLwL4/5HGVFO15PG2TM7rbrmbM+D6c6mBSQ8gyF9lUdJw8aaXtuCHbOBHvEh0KPnPFCaP+OKqNhFFWUPMIIB\
        AgYJKoZIhvcNAQcBoIH0BIHxMIHuMIHrBgsqhkiG9w0BDAoBAqCBtDCBsTAcBgoqhkiG9w0BDAEDMA4ECEoR1w4w2gY5AgIIAASB\
        kMtBLj8I8/SVHauo/R7EKZja9ijj9MkmlIxhjPhiUV/UzS1TrHUMLVcDB+ddHJNmdMmSP3Ctuc7M8rZWRKpvLr1VvAkzbXMPAegx\
        9jUX5S6GxwcSp/0ZiGvUjdpb+jd9vpt7gmMgPO0lA2Nq9jpdC5eHbngCAXBySYwUQXcXB1/UeEhubVgDw8O738fT1Ap3wzElMCMG\
        CSqGSIb3DQEJFTEWBBRKvNPgnvvbztxtB+jHFQmqqbQx1zAxMCEwCQYFKw4DAhoFAAQUEOwsG0Li1+AtfWxEMwkv0HJVv/gECDio\
        r9RSOXFPAgIIAA==
        """

    func parameters() throws -> NWParameters {
        let options = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true] as [CFString: Any]
        var items: CFArray?
        guard let data = Data(base64Encoded: rawValue),
            SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
            let item = (items as? [[String: Any]])?.first,
            let value = item[kSecImportItemIdentity as String],
            let identity = sec_identity_create(value as! SecIdentity)
        else { throw URLError(.clientCertificateRejected) }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        return NWParameters(tls: tls)
    }
}
