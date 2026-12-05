package libmihomo

import (
	"context"
	"errors"
	"time"

	pb "github.com/proxycat/libmihomo/proto/command"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func (*commandServiceImpl) ListScriptJobs(context.Context, *pb.ListScriptJobsRequest) (*pb.ListScriptJobsResponse, error) {
	return &pb.ListScriptJobsResponse{JobsJson: []byte(listScriptJobs())}, nil
}

func (*commandServiceImpl) RunScriptJob(ctx context.Context, req *pb.RunScriptJobRequest) (*pb.RunScriptJobResponse, error) {
	output, err := runScriptJob(ctx, req.Name, req.Input)
	if err != nil {
		return nil, status.Error(codes.FailedPrecondition, err.Error())
	}
	return &pb.RunScriptJobResponse{Output: output}, nil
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

// ScriptJobResult also represents a successful execution with empty output.
type ScriptJobResult struct {
	Output string
}

func (c *CommandClient) RunScriptJob(name, input string) (*ScriptJobResult, error) {
	cli := c.grpcClient()
	if cli == nil {
		return nil, errors.New("command IPC is not connected")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	reply, err := cli.RunScriptJob(ctx, &pb.RunScriptJobRequest{Name: name, Input: input})
	if err != nil {
		return nil, errors.New(grpcMessage(err))
	}
	return &ScriptJobResult{Output: reply.Output}, nil
}
