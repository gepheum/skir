package build.skir.rpc

import io.netty.handler.ssl.ApplicationProtocolConfig
import io.netty.handler.ssl.ApplicationProtocolNames
import io.netty.handler.ssl.ClientAuth
import io.netty.handler.ssl.SslContext
import io.netty.handler.ssl.SslContextBuilder
import io.netty.handler.ssl.SslProvider
import io.netty.handler.ssl.util.InsecureTrustManagerFactory
import java.io.ByteArrayInputStream
import java.nio.file.Files
import java.nio.file.Path

/**
 * TLS and mutual-TLS (mTLS) configuration for [RpcServer].
 *
 * @property certChainPem PEM-encoded server certificate chain bytes.
 * @property privateKeyPem PEM-encoded PKCS#8 server private key bytes.
 * @property clientCaCertPem Optional PEM-encoded CA bundle used to verify
 *     client certificates (mTLS).
 * @property requireClientCert When `true`, requires and verifies client TLS
 *     certificates (mTLS). Verified certificates are exposed on
 *     [ServerCallContext.tlsPeerCertificates].
 */
data class TlsServerOptions(
    val certChainPem: ByteArray,
    val privateKeyPem: ByteArray,
    val clientCaCertPem: ByteArray? = null,
    val requireClientCert: Boolean = false,
) {
    companion object {
        /** Loads [TlsServerOptions] from PEM certificate and private key files on disk. */
        @JvmStatic
        @JvmOverloads
        fun fromFiles(
            certChainPath: Path,
            privateKeyPath: Path,
            clientCaCertPath: Path? = null,
            requireClientCert: Boolean = false,
        ): TlsServerOptions =
            TlsServerOptions(
                certChainPem = Files.readAllBytes(certChainPath),
                privateKeyPem = Files.readAllBytes(privateKeyPath),
                clientCaCertPem = clientCaCertPath?.let { Files.readAllBytes(it) },
                requireClientCert = requireClientCert,
            )
    }

    internal fun buildSslContext(): SslContext {
        val builder =
            SslContextBuilder
                .forServer(ByteArrayInputStream(certChainPem), ByteArrayInputStream(privateKeyPem))
                .sslProvider(SslProvider.JDK)
                .applicationProtocolConfig(
                    ApplicationProtocolConfig(
                        ApplicationProtocolConfig.Protocol.ALPN,
                        ApplicationProtocolConfig.SelectorFailureBehavior.NO_ADVERTISE,
                        ApplicationProtocolConfig.SelectedListenerFailureBehavior.ACCEPT,
                        ApplicationProtocolNames.HTTP_2,
                        ApplicationProtocolNames.HTTP_1_1,
                    ),
                )

        if (clientCaCertPem != null) {
            builder.trustManager(ByteArrayInputStream(clientCaCertPem))
        }
        builder.clientAuth(
            when {
                requireClientCert -> ClientAuth.REQUIRE
                clientCaCertPem != null -> ClientAuth.OPTIONAL
                else -> ClientAuth.NONE
            },
        )
        return builder.build()
    }
}

/**
 * TLS and mutual-TLS (mTLS) configuration for [StreamingRpcClient].
 *
 * @property caCertPem Optional PEM-encoded CA bundle used to verify the
 *     server's certificate (uses JVM default trust store when `null`).
 * @property clientCertPem Optional PEM-encoded client certificate chain for
 *     mutual TLS (mTLS).
 * @property clientKeyPem Optional PEM-encoded PKCS#8 client private key for
 *     mutual TLS (mTLS).
 * @property insecureSkipVerify Disables server certificate verification (for
 *     local testing only). Defaults to `false`.
 * @property serverNameOverride Optional SNI / hostname verification override.
 */
data class TlsClientOptions(
    val caCertPem: ByteArray? = null,
    val clientCertPem: ByteArray? = null,
    val clientKeyPem: ByteArray? = null,
    val insecureSkipVerify: Boolean = false,
    val serverNameOverride: String? = null,
) {
    companion object {
        /** Loads [TlsClientOptions] from PEM files on disk. */
        @JvmStatic
        @JvmOverloads
        fun fromFiles(
            caCertPath: Path? = null,
            clientCertPath: Path? = null,
            clientKeyPath: Path? = null,
            insecureSkipVerify: Boolean = false,
            serverNameOverride: String? = null,
        ): TlsClientOptions =
            TlsClientOptions(
                caCertPem = caCertPath?.let { Files.readAllBytes(it) },
                clientCertPem = clientCertPath?.let { Files.readAllBytes(it) },
                clientKeyPem = clientKeyPath?.let { Files.readAllBytes(it) },
                insecureSkipVerify = insecureSkipVerify,
                serverNameOverride = serverNameOverride,
            )
    }

    internal fun buildSslContext(): SslContext {
        val builder =
            SslContextBuilder
                .forClient()
                .sslProvider(SslProvider.JDK)
                .applicationProtocolConfig(
                    ApplicationProtocolConfig(
                        ApplicationProtocolConfig.Protocol.ALPN,
                        ApplicationProtocolConfig.SelectorFailureBehavior.NO_ADVERTISE,
                        ApplicationProtocolConfig.SelectedListenerFailureBehavior.ACCEPT,
                        ApplicationProtocolNames.HTTP_2,
                    ),
                )

        if (insecureSkipVerify) {
            builder.trustManager(InsecureTrustManagerFactory.INSTANCE)
        } else if (caCertPem != null) {
            builder.trustManager(ByteArrayInputStream(caCertPem))
        }
        if (clientCertPem != null && clientKeyPem != null) {
            builder.keyManager(ByteArrayInputStream(clientCertPem), ByteArrayInputStream(clientKeyPem))
        }
        return builder.build()
    }
}
