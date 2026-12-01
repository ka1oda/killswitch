using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;

namespace KillSwitch.Core;

/// <summary>IPv4 STUN Binding Request to Google's public STUN server (RFC 5389).</summary>
public static class Stun
{
    public const string Host = "stun.l.google.com";
    public const int Port = 19302;
    static readonly byte[] Cookie = { 0x21, 0x12, 0xa4, 0x42 };
    static readonly TimeSpan Resend = TimeSpan.FromMilliseconds(300);

    public static byte[] BindingRequest()
    {
        var request = new byte[20];
        request[1] = 1;
        Cookie.CopyTo(request, 4);
        RandomNumberGenerator.Fill(request.AsSpan(8, 12));
        return request;
    }

    /// <summary>XOR-MAPPED-ADDRESS (IPv4) from a Binding Success Response to <paramref name="request"/>.</summary>
    public static string? MappedIPv4(ReadOnlySpan<byte> bytes, ReadOnlySpan<byte> request)
    {
        if (request.Length != 20 || bytes.Length < 20 || bytes[0] != 1 || bytes[1] != 1) return null;
        if (!bytes.Slice(4, 16).SequenceEqual(request.Slice(4, 16))) return null;
        int Word(ReadOnlySpan<byte> b, int o) => b[o] << 8 | b[o + 1];
        var size = Word(bytes, 2);
        if (size % 4 != 0 || size != bytes.Length - 20) return null;
        var offset = 20;
        string? ip = null;
        while (offset + 4 <= bytes.Length)
        {
            var tag = Word(bytes, offset);
            var length = Word(bytes, offset + 2);
            var value = offset + 4;
            var end = value + ((length + 3) & ~3);
            if (end > bytes.Length) return null;
            if (tag == 0x0020)
            {
                if (ip != null || length != 8 || bytes[value + 1] != 1) return null;
                var octets = new string[4];
                for (var i = 0; i < 4; i++) octets[i] = (bytes[value + 4 + i] ^ Cookie[i]).ToString();
                ip = string.Join(".", octets);
            }
            offset = end;
        }
        return ip;
    }

    /// <summary>Returns the external IPv4, or a short error description prefixed with "!".</summary>
    public static async Task<(string? Ip, string Detail, int Millis)> MeasureAsync(TimeSpan timeout, CancellationToken token)
    {
        var watch = Stopwatch.StartNew();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(timeout);
        var sent = 0;
        try
        {
            var addresses = await Dns.GetHostAddressesAsync(Host, AddressFamily.InterNetwork, deadline.Token);
            if (addresses.Length == 0) return (null, "no IPv4 address for " + Host, (int)watch.ElapsedMilliseconds);
            var server = new IPEndPoint(addresses[0], Port);
            using var udp = new UdpClient(new IPEndPoint(IPAddress.Any, 0));
            var request = BindingRequest();
            var receive = udp.ReceiveAsync(deadline.Token).AsTask();
            while (true)
            {
                await udp.SendAsync(request, server, deadline.Token);
                sent++;
                var finished = await Task.WhenAny(receive, Task.Delay(Resend, deadline.Token));
                if (finished == receive)
                {
                    var reply = await receive;
                    var ip = MappedIPv4(reply.Buffer, request);
                    if (ip != null) return (ip, ip, (int)watch.ElapsedMilliseconds);
                    receive = udp.ReceiveAsync(deadline.Token).AsTask();
                }
            }
        }
        catch (OperationCanceledException)
        {
            if (token.IsCancellationRequested) return (null, "cancelled", (int)watch.ElapsedMilliseconds);
            return (null, sent == 0 ? "STUN timeout (no UDP path)" : $"STUN timeout (sent {sent} requests, no reply)", (int)watch.ElapsedMilliseconds);
        }
        catch (Exception error)
        {
            return (null, "STUN error: " + error.GetType().Name + " " + error.Message, (int)watch.ElapsedMilliseconds);
        }
    }
}
