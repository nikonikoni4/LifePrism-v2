import type {
  CommitmentDto,
  CommitmentListDto,
  CommitmentStatus,
  CreateCommitmentInputDto,
  UpdateCommitmentInputDto,
} from '@bridge/types';
import { commitmentsAdapter } from '@renderer/platform/commitmentsAdapter';

export const commitmentsApi = {
  list(status?: CommitmentStatus): Promise<CommitmentListDto> {
    return commitmentsAdapter.list(status);
  },
  create(input: CreateCommitmentInputDto): Promise<CommitmentDto> {
    return commitmentsAdapter.create(input);
  },
  update(input: UpdateCommitmentInputDto): Promise<CommitmentDto> {
    return commitmentsAdapter.update(input);
  },
  delete(
    commitmentId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ deleted: boolean }> {
    return commitmentsAdapter.delete(commitmentId, connectionGen, expectedInstanceId);
  },
};
