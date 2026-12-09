using System.Buffers;
using System.IO.Pipelines;
using System.Net;
using System.Net.Sockets;
using System.Threading.Channels;
using Microsoft.AspNetCore.Connections;
using Microsoft.AspNetCore.Http.Features;

namespace SkirRpc;

/// <summary>
/// Single-port cleartext TCP demultiplexer that peeks the first 4 bytes of each accepted TCP socket:
/// if they match <c>"PRI "</c> (HTTP/2 prior-knowledge connection preface), the connection is handed
/// to Kestrel's HTTP/2 (<c>h2c</c>) listener; otherwise it is handed to Kestrel's HTTP/1.1 listener.
/// </summary>
internal sealed class CleartextProtocolMultiplexer : IConnectionListenerFactory, IAsyncDisposable
{
    private static ReadOnlySpan<byte> Http2PrefacePrefix => "PRI "u8;

    private readonly TcpListener _tcpListener;
    private readonly Channel<ConnectionContext> _http1Channel = Channel.CreateUnbounded<ConnectionContext>();
    private readonly Channel<ConnectionContext> _http2Channel = Channel.CreateUnbounded<ConnectionContext>();
    private readonly CancellationTokenSource _stopCts = new();
    private Task? _acceptLoopTask;
    private int _boundListeners;

    public IPEndPoint BoundEndPoint { get; private set; }

    public CleartextProtocolMultiplexer(IPAddress address, int port)
    {
        _tcpListener = new TcpListener(address, port);
        _tcpListener.Server.NoDelay = true;
        _tcpListener.Start();
        BoundEndPoint = (IPEndPoint)_tcpListener.LocalEndpoint;
    }

    public ValueTask<IConnectionListener> BindAsync(EndPoint endpoint, CancellationToken cancellationToken = default)
    {
        if (endpoint is MultiplexerEndPoint mp)
        {
            var channel = mp.IsHttp2 ? _http2Channel : _http1Channel;
            if (Interlocked.Increment(ref _boundListeners) == 1)
            {
                _acceptLoopTask = Task.Run(AcceptLoopAsync, CancellationToken.None);
            }
            return ValueTask.FromResult<IConnectionListener>(new ChannelConnectionListener(BoundEndPoint, channel));
        }

        throw new NotSupportedException($"Unexpected endpoint type: {endpoint.GetType().Name}");
    }

    public void StopAccepting()
    {
        try
        {
            _stopCts.Cancel();
        }
        catch
        {
            // Ignore.
        }
        try
        {
            _tcpListener.Stop();
        }
        catch
        {
            // Ignore.
        }
        _http1Channel.Writer.TryComplete();
        _http2Channel.Writer.TryComplete();
    }

    private async Task AcceptLoopAsync()
    {
        while (!_stopCts.IsCancellationRequested)
        {
            Socket socket;
            try
            {
                socket = await _tcpListener.AcceptSocketAsync(_stopCts.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (SocketException) when (_stopCts.IsCancellationRequested)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }
            catch
            {
                continue;
            }

            _ = Task.Run(() => DispatchSocketAsync(socket), CancellationToken.None);
        }
    }

    private async Task DispatchSocketAsync(Socket socket)
    {
        try
        {
            socket.NoDelay = true;
            byte[] prefix = new byte[4];
            int totalRead = 0;

            using var peekCts = CancellationTokenSource.CreateLinkedTokenSource(_stopCts.Token);
            peekCts.CancelAfter(TimeSpan.FromSeconds(10));

            while (totalRead < 4)
            {
                int n = await socket.ReceiveAsync(
                    prefix.AsMemory(totalRead, 4 - totalRead),
                    SocketFlags.None,
                    peekCts.Token).ConfigureAwait(false);
                if (n == 0)
                {
                    if (totalRead == 0)
                    {
                        socket.Dispose();
                        return;
                    }
                    break;
                }
                totalRead += n;
                // If the very first byte isn't 'P', it cannot be "PRI " — hand off immediately to HTTP/1.1!
                if (prefix[0] != (byte)'P')
                    break;
            }

            bool isHttp2 = totalRead == 4 && prefix.AsSpan(0, 4).SequenceEqual(Http2PrefacePrefix);
            var conn = new PrefixedSocketConnectionContext(socket, prefix.AsMemory(0, totalRead));
            var target = isHttp2 ? _http2Channel.Writer : _http1Channel.Writer;
            if (!target.TryWrite(conn))
            {
                await conn.DisposeAsync().ConfigureAwait(false);
            }
        }
        catch
        {
            try { socket.Dispose(); } catch { /* ignore */ }
        }
    }

    public async ValueTask DisposeAsync()
    {
        StopAccepting();
        if (_acceptLoopTask is not null)
        {
            try { await _acceptLoopTask.ConfigureAwait(false); } catch { /* ignore */ }
        }
        _stopCts.Dispose();
    }
}

internal sealed class MultiplexerEndPoint(bool isHttp2) : EndPoint
{
    public bool IsHttp2 { get; } = isHttp2;
}

internal sealed class ChannelConnectionListener(
    EndPoint endPoint,
    Channel<ConnectionContext> channel) : IConnectionListener
{
    public EndPoint EndPoint { get; } = endPoint;

    public async ValueTask<ConnectionContext?> AcceptAsync(CancellationToken cancellationToken = default)
    {
        try
        {
            while (await channel.Reader.WaitToReadAsync(cancellationToken).ConfigureAwait(false))
            {
                if (channel.Reader.TryRead(out var conn))
                    return conn;
            }
            return null;
        }
        catch (OperationCanceledException)
        {
            return null;
        }
    }

    public ValueTask UnbindAsync(CancellationToken cancellationToken = default)
    {
        channel.Writer.TryComplete();
        return ValueTask.CompletedTask;
    }

    public ValueTask DisposeAsync()
    {
        channel.Writer.TryComplete();
        return ValueTask.CompletedTask;
    }
}

internal sealed class PrefixedSocketConnectionContext : ConnectionContext
{
    private readonly Socket _socket;
    private readonly Pipe _inputPipe = new();
    private readonly Pipe _outputPipe = new();
    private readonly CancellationTokenSource _closedCts = new();
    private readonly Task _readPump;
    private readonly Task _writePump;
    private int _disposed;

    public override string ConnectionId { get; set; } = Guid.NewGuid().ToString("N");
    public override IFeatureCollection Features { get; } = new FeatureCollection();
    public override IDictionary<object, object?> Items { get; set; } = new Dictionary<object, object?>();
    public override IDuplexPipe Transport { get; set; }
    public override EndPoint? LocalEndPoint { get; set; }
    public override EndPoint? RemoteEndPoint { get; set; }

    public PrefixedSocketConnectionContext(Socket socket, ReadOnlyMemory<byte> initialPrefix)
    {
        _socket = socket;
        LocalEndPoint = socket.LocalEndPoint;
        RemoteEndPoint = socket.RemoteEndPoint;
        Transport = new DuplexPipe(_inputPipe.Reader, _outputPipe.Writer);

        _readPump = Task.Run(() => PumpSocketToInputPipeAsync(initialPrefix), CancellationToken.None);
        _writePump = Task.Run(PumpOutputPipeToSocketAsync, CancellationToken.None);
    }

    public override void Abort() => Abort(new ConnectionAbortedException());

    public override void Abort(ConnectionAbortedException abortReason)
    {
        try { _closedCts.Cancel(); } catch { /* ignore */ }
        try { _socket.Shutdown(SocketShutdown.Both); } catch { /* ignore */ }
        try { _socket.Close(); } catch { /* ignore */ }
    }

    private async Task PumpSocketToInputPipeAsync(ReadOnlyMemory<byte> initialPrefix)
    {
        Exception? error = null;
        try
        {
            if (initialPrefix.Length > 0)
            {
                Memory<byte> mem = _inputPipe.Writer.GetMemory(initialPrefix.Length);
                initialPrefix.CopyTo(mem);
                _inputPipe.Writer.Advance(initialPrefix.Length);
                FlushResult flush = await _inputPipe.Writer.FlushAsync(_closedCts.Token).ConfigureAwait(false);
                if (flush.IsCompleted || flush.IsCanceled)
                    return;
            }

            while (!_closedCts.IsCancellationRequested)
            {
                Memory<byte> memory = _inputPipe.Writer.GetMemory(4096);
                int bytesRead = await _socket.ReceiveAsync(memory, SocketFlags.None, _closedCts.Token).ConfigureAwait(false);
                if (bytesRead == 0)
                    break;

                _inputPipe.Writer.Advance(bytesRead);
                FlushResult result = await _inputPipe.Writer.FlushAsync(_closedCts.Token).ConfigureAwait(false);
                if (result.IsCompleted || result.IsCanceled)
                    break;
            }
        }
        catch (OperationCanceledException)
        {
            // Normal close.
        }
        catch (SocketException)
        {
            // Peer closed or reset.
        }
        catch (ObjectDisposedException)
        {
            // Normal close.
        }
        catch (Exception ex)
        {
            error = ex;
        }
        finally
        {
            await _inputPipe.Writer.CompleteAsync(error).ConfigureAwait(false);
        }
    }

    private async Task PumpOutputPipeToSocketAsync()
    {
        Exception? error = null;
        try
        {
            while (true)
            {
                ReadResult result = await _outputPipe.Reader.ReadAsync(_closedCts.Token).ConfigureAwait(false);
                ReadOnlySequence<byte> buffer = result.Buffer;

                foreach (ReadOnlyMemory<byte> segment in buffer)
                {
                    if (segment.Length > 0)
                    {
                        await _socket.SendAsync(segment, SocketFlags.None, _closedCts.Token).ConfigureAwait(false);
                    }
                }

                _outputPipe.Reader.AdvanceTo(buffer.End);
                if (result.IsCompleted || result.IsCanceled)
                    break;
            }
        }
        catch (OperationCanceledException)
        {
            // Normal close.
        }
        catch (SocketException)
        {
            // Peer closed or reset.
        }
        catch (ObjectDisposedException)
        {
            // Normal close.
        }
        catch (Exception ex)
        {
            error = ex;
        }
        finally
        {
            await _outputPipe.Reader.CompleteAsync(error).ConfigureAwait(false);
            try { _socket.Shutdown(SocketShutdown.Send); } catch { /* ignore */ }
        }
    }

    public override async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;

        try { _closedCts.Cancel(); } catch { /* ignore */ }
        try { _socket.Dispose(); } catch { /* ignore */ }
        try { await Task.WhenAll(_readPump, _writePump).ConfigureAwait(false); } catch { /* ignore */ }
        _closedCts.Dispose();
    }

    private sealed class DuplexPipe(PipeReader input, PipeWriter output) : IDuplexPipe
    {
        public PipeReader Input { get; } = input;
        public PipeWriter Output { get; } = output;
    }
}
