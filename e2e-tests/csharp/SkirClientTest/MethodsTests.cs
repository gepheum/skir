using SkirClient;
using Skirout_Service;

namespace SkirClientTest;

public sealed class MethodsTests
{
    [Fact]
    public void GeneratedMethodVariations()
    {
        Method<GetUserRequest, GetUserResponse> unary = Methods.GetUser;
        ResponseStreamingMethod<string, User> serverStream = Methods.WatchUsers;
        RequestStreamingMethod<User, AddUserResponse> clientStream = Methods.UploadUsers;
        BidiStreamingMethod<User, User?> bidiStream = Methods.TransformUsers;

        Assert.False(unary.RequestStream);
        Assert.False(unary.ResponseStream);

        Assert.False(serverStream.RequestStream);
        Assert.True(serverStream.ResponseStream);
        Assert.Equal(23457, serverStream.Number);

        Assert.True(clientStream.RequestStream);
        Assert.False(clientStream.ResponseStream);
        Assert.Equal(23458, clientStream.Number);

        Assert.True(bidiStream.RequestStream);
        Assert.True(bidiStream.ResponseStream);
        Assert.Equal(23459, bidiStream.Number);
    }
}
