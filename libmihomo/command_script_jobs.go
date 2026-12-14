package libmihomo

import (
	"context"
	"errors"
	"time"

	"github.com/metacubex/mihomo/component/scriptjob"
	pb "github.com/proxycat/libmihomo/proto/command"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
)

const scriptJobIDHeader = "proxycat-script-job-id"
const notificationTapHeader = "proxycat-notification-tap"

func (*commandServiceImpl) ListScriptJobs(context.Context, *pb.ListScriptJobsRequest) (*pb.ListScriptJobsResponse, error) {
	return &pb.ListScriptJobsResponse{JobsJson: []byte(listScriptJobs())}, nil
}

func (*commandServiceImpl) RunScriptJob(ctx context.Context, req *pb.RunScriptJobRequest) (*pb.RunScriptJobResponse, error) {
	if taps := metadata.ValueFromIncomingContext(ctx, notificationTapHeader); len(taps) == 1 && req.Name == "" && req.Input == "" {
		err := consumeNotificationTap(ctx, taps[0])
		if err != nil && !errors.Is(err, scriptjob.ErrUnavailable) {
			return nil, status.Error(codes.FailedPrecondition, "notification event failed")
		}
		return &pb.RunScriptJobResponse{}, nil
	}
	ids := metadata.ValueFromIncomingContext(ctx, scriptJobIDHeader)
	if len(ids) != 1 || ids[0] == "" {
		return nil, status.Error(codes.FailedPrecondition, "script job identity is required")
	}
	output, err := runScriptJob(ctx, req.Name, ids[0], req.Input)
	if errors.Is(err, scriptjob.ErrUnavailable) {
		return nil, status.Error(codes.NotFound, err.Error())
	}
	if err != nil {
		return nil, status.Error(codes.FailedPrecondition, err.Error())
	}
	return &pb.RunScriptJobResponse{Output: output}, nil
}

// HandleNotificationTap uses the job channel without granting the caller a
// general-purpose event-dispatch API.
func (c *CommandClient) HandleNotificationTap(token string) error {
	cli := c.grpcClient()
	if cli == nil {
		return errors.New("command IPC is not connected")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	ctx = metadata.AppendToOutgoingContext(ctx, notificationTapHeader, token)
	_, err := cli.RunScriptJob(ctx, &pb.RunScriptJobRequest{})
	if err != nil {
		return errors.New(grpcMessage(err))
	}
	return nil
}

// ListScriptJobs returns JSON descriptors from the active tunnel process.
func (c *CommandClient) ListScriptJobs() ([]byte, error) {
	cli := c.grpcClient()
	if cli == nil {
		return nil, errors.New("command IPC is not connected")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	reply, err := cli.ListScriptJobs(ctx, &pb.ListScriptJobsRequest{})
	if err != nil {
		return nil, errors.New(grpcMessage(err))
	}
	return reply.JobsJson, nil
}

// ScriptJobResult distinguishes a missing or replaced job from empty output.
type ScriptJobResult struct {
	Output      string
	Unavailable bool
}

func (c *CommandClient) RunScriptJob(name, id, input string) (*ScriptJobResult, error) {
	cli := c.grpcClient()
	if cli == nil {
		return nil, errors.New("command IPC is not connected")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	ctx = metadata.AppendToOutgoingContext(ctx, scriptJobIDHeader, id)
	reply, err := cli.RunScriptJob(ctx, &pb.RunScriptJobRequest{Name: name, Input: input})
	if status.Code(err) == codes.NotFound {
		return &ScriptJobResult{Unavailable: true}, nil
	}
	if err != nil {
		return nil, errors.New(grpcMessage(err))
	}
	return &ScriptJobResult{Output: reply.Output}, nil
}
